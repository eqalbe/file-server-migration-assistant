#Requires -Version 5.1
<#
    File Server Migration Assistant
    https://github.com/eqalbe/file-server-migration-assistant

    Moves a Windows file server to a new server in five steps:
        1. Check    compare the two servers and build the copy list
        2. Copy     robocopy each data drive (runs as a scheduled task on the new server)
        3. Shares   recreate the shares with the same permissions
        4. Verify   compare shares, permissions, folder counts and file hashes
        5. Cutover  checklist for swapping names and IPs

    Run it on an admin PC with WinRM access to both servers.
#>

Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic
[Windows.Forms.Application]::EnableVisualStyles()

# ============================================================ STATE
$script:Cred     = $null    # account used for remoting and for the copy task
$script:CopyList = @()      # what Start copy works on (ticked rows)
$script:AllItems = @()      # everything Check found
$script:Extra    = @()      # extra folders added with 'Add folder...'
$script:OldIP    = ''
$script:OldGW    = ''
$OutDir = Join-Path $env:USERPROFILE 'Documents\FileServerMigration'
New-Item $OutDir -ItemType Directory -Force | Out-Null

# ============================================================ HELPERS
function Log([string]$msg) { $logBox.AppendText("[$(Get-Date -Format HH:mm:ss)] $msg`r`n") }

function OldServer { $txtOld.Text.Trim().ToUpper() }
function NewServer { $txtNew.Text.Trim().ToUpper() }

# Run a script block on a server (uses the signed-in account if there is one)
function Invoke-On([string]$Computer, [scriptblock]$Script, [object[]]$Arguments = @()) {
    $p = @{ ComputerName = $Computer; ScriptBlock = $Script; ArgumentList = $Arguments; ErrorAction = 'Stop' }
    if ($script:Cred) { $p.Credential = $script:Cred }
    Invoke-Command @p
}

# Run some work with a wait cursor and a friendly error message
function Busy([scriptblock]$Work, [switch]$OldOnly) {
    if (-not (OldServer)) { [void][Windows.Forms.MessageBox]::Show('Enter the old server name first.'); return }
    if (-not $OldOnly -and -not (NewServer)) { [void][Windows.Forms.MessageBox]::Show('Enter the new server name first.'); return }
    $form.Cursor = 'WaitCursor'; [Windows.Forms.Application]::DoEvents()
    try   { & $Work }
    catch {
        $m = $_.Exception.Message
        Log "ERROR: $m"
        if ($_.InvocationInfo) { Log "   at line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())" }
        $hint = if ($m -match 'access.?denied|Access is denied') {
                    "Your account isn't an administrator on that server.`n`nClick 'Sign in...' (top of the window) and use an account that is a local admin on BOTH servers, for example your DOMAIN\admin account."
                } elseif ($m -match 'cannot find the computer|cannot be resolved|could not resolve|WinRM cannot complete|network path') {
                    "Can't reach that server. Check the name is spelled right and that WinRM is enabled on it (Enable-PSRemoting -Force)."
                } else { $m }
        [void][Windows.Forms.MessageBox]::Show($hint, 'Something went wrong')
    }
    finally { $form.Cursor = 'Default' }
}

# Put rows in a grid and colour them by their Status column
function Show-Rows($grid, $rows) {
    $dt = New-Object System.Data.DataTable
    $rows = @($rows | Where-Object { $_ })
    $skip = 'PSComputerName','RunspaceId','PSShowComputerName'
    if ($rows.Count) {
        $names = $rows[0].PSObject.Properties.Name | Where-Object { $_ -notin $skip }
        foreach ($n in $names) { [void]$dt.Columns.Add($n) }
        foreach ($r in $rows) { $dr = $dt.NewRow(); foreach ($n in $names) { $dr[$n] = [string]$r.$n }; $dt.Rows.Add($dr) }
    }
    $grid.DataSource = $dt
    $grid.AutoResizeColumns()
}
function Paint-Status($grid) {
    if (-not $grid.Columns.Contains('Status')) { return }
    foreach ($row in $grid.Rows) {
        $row.DefaultCellStyle.BackColor = switch -Regex ([string]$row.Cells['Status'].Value) {
            '^(FAIL|ERROR|Missing|No |Not enough|DONE WITH)' { [Drawing.Color]::FromArgb(248,215,218); break }
            '^(OK|PASS|DONE|Ready|Already)'                  { [Drawing.Color]::FromArgb(212,237,218); break }
            '^(WARN|COPYING|Not started|DFS)'                { [Drawing.Color]::FromArgb(255,243,205); break }
            default                                   { [Drawing.Color]::White }
        }
    }
}

# Check tab: same grid, but with a tickable Copy column
function Show-CheckRows($rows) {
    $cols = 'Status','What','Shared','Source','Dest','SizeGB','UsedGB'
    $dt = New-Object System.Data.DataTable
    [void]$dt.Columns.Add('Copy', [bool])
    foreach ($c in $cols) { [void]$dt.Columns.Add($c) }
    foreach ($r in $rows) { $dr = $dt.NewRow(); $dr['Copy'] = [bool]$r.Copy; foreach ($c in $cols) { $dr[$c] = [string]$r.$c }; $dt.Rows.Add($dr) }
    $gridCheck.DataSource = $dt
    $gridCheck.ReadOnly = $false
    foreach ($col in $gridCheck.Columns) { $col.ReadOnly = ($col.Name -ne 'Copy') }
    $gridCheck.AutoResizeColumns()
}
function Get-TickedItems {
    $gridCheck.EndEdit() | Out-Null
    $dt = $gridCheck.DataSource
    if (-not $dt) { return @() }
    $dests = @($dt.Rows | Where-Object { $_['Copy'] -eq $true -and [string]$_['Status'] -like 'OK*' } | ForEach-Object { [string]$_['Dest'] })
    @($script:AllItems | Where-Object { $_.Dest -in $dests })
}

# Quote a path for robocopy only if it has spaces (and never end a quoted path with \)
function Q([string]$p) { if ($p -match ' ') { '"' + $p.TrimEnd('\') + '"' } else { $p } }

# ============================================================ STEP 1: CHECK
function Step-Check {
    $old = OldServer; $new = NewServer
    Log $(if ($new) { "Checking $old and $new ..." } else { "Planning: checking $old only (no new server yet) ..." })

    $o = Invoke-On $old {
        [pscustomobject]@{
            Volumes = Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' } |
                      Select-Object DriveLetter, FileSystemLabel, @{n='SizeGB';e={[math]::Round($_.Size/1GB)}}, @{n='UsedGB';e={[math]::Round(($_.Size-$_.SizeRemaining)/1GB)}}
            Folders = Get-ChildItem C:\ -Directory -Force -ErrorAction SilentlyContinue | Where-Object {
                          -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                          -not (($_.Attributes -band [IO.FileAttributes]::Hidden) -and ($_.Attributes -band [IO.FileAttributes]::System)) -and
                          $_.Name -notin 'Windows','Windows.old','Program Files','Program Files (x86)','ProgramData','Users','PerfLogs',
                                         'Recovery','Boot','Config.Msi','MSOCache','DFSRoots','$WINDOWS.~BT','$Windows.~WS','$WinREAgent','$SysReset' } |
                      Select-Object -ExpandProperty FullName
            Shares  = Get-SmbShare | Where-Object { -not $_.Special -and $_.ShareType -eq 'FileSystemDirectory' -and $_.Name -ne 'print$' -and $_.Path -notmatch '^C:\\Windows' } | Select-Object Name, Path
            DFS     = (Get-WindowsFeature FS-DFS-Namespace, FS-DFS-Replication -ErrorAction SilentlyContinue | Where-Object Installed).Name -join ', '
            SMB1    = @(Get-SmbSession -ErrorAction SilentlyContinue | Where-Object { $_.Dialect -lt 2 }).Count
            GW      = (Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1).IPv4DefaultGateway.NextHop
            IP      = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -ne '127.0.0.1' -and $_.PrefixOrigin -eq 'Manual' } | Select-Object -First 1).IPAddress
        }
    }
    $n = if (-not $new) { @() } else { Invoke-On $new {
        Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' } |
            Select-Object DriveLetter, @{n='FreeGB';e={[math]::Round($_.SizeRemaining/1GB)}}, @{n='UsedGB';e={[math]::Round(($_.Size-$_.SizeRemaining)/1GB)}}
    } }
    $script:OldIP = $o.IP; $script:OldGW = $o.GW

    # What to copy: every data drive, plus any shared folder that lives on C:
    $items = @()
    foreach ($v in $o.Volumes | Where-Object DriveLetter -ne 'C') {
        $items += [pscustomobject]@{ Tag = "$($v.DriveLetter)"; What = "$($v.DriveLetter): drive ($($v.FileSystemLabel))"
                                     Source = "\\$old\$($v.DriveLetter)`$"; Dest = "$($v.DriveLetter):\"; Drive = "$($v.DriveLetter)"; UsedGB = $v.UsedGB; SizeGB = $v.SizeGB }
    }
    $sharePaths = @($o.Shares | ForEach-Object { $_.Path.TrimEnd('\') })
    $isShared = { param($f) [bool]($sharePaths | Where-Object { ($_ + '\').StartsWith($f + '\', 'OrdinalIgnoreCase') }) }
    $cItems = @($o.Folders)
    # shares on C: that sit inside a hidden system folder still get their own row
    foreach ($sp in $sharePaths | Where-Object { $_ -match '^C:\\' -and $_ -notmatch '^C:\\DFSRoots' }) {
        if (-not ($cItems | Where-Object { ($sp + '\').StartsWith($_ + '\', 'OrdinalIgnoreCase') })) { $cItems += $sp }
    }
    foreach ($f in $cItems) {
        $rel = $f.Substring(3)
        $items += [pscustomobject]@{ Tag = 'C-' + ($rel -replace '[^A-Za-z0-9]+','_'); What = "Folder $f"
                                     Source = "\\$old\C`$\$rel"; Dest = $f; Drive = 'C'; UsedGB = ''; Shared = $(if (& $isShared $f) { 'Yes' } else { '' }) }
    }

    # Extra folders the user added (a folder replaces any smaller items inside it)
    foreach ($x in $script:Extra) {
        $drv = $x.Substring(0,1).ToUpper()
        if ($items | Where-Object { $_.Drive -eq $drv -and $_.UsedGB }) { continue }   # whole drive already copied
        $items = @($items | Where-Object { -not ($_.Dest.TrimEnd('\') + '\').StartsWith($x + '\', 'OrdinalIgnoreCase') })
        $rel = $x.Substring(3)
        $items += [pscustomobject]@{ Tag = "$drv-" + ($rel -replace '[^A-Za-z0-9]+','_'); What = "Folder $x (added)"
                                     Source = "\\$old\$drv`$\$rel"; Dest = $x; Drive = $drv; UsedGB = '' }
    }

    $rows = foreach ($i in $items) {
        $nv = $n | Where-Object DriveLetter -eq $i.Drive
        $status = if (-not $new) { 'Plan' }
                  elseif (-not $nv) { "No $($i.Drive): drive on $new" }
                  elseif ($i.UsedGB -and ($nv.FreeGB + $nv.UsedGB) -lt $i.UsedGB) { "Not enough space on $new" }
                  elseif ($i.UsedGB -and $nv.UsedGB -ge 0.8 * $i.UsedGB) { 'OK (already copied)' }
                  elseif ($i.UsedGB -and $nv.FreeGB -lt $i.UsedGB - $nv.UsedGB) { "Not enough space on $new" }
                  else { 'OK' }
        $i | Add-Member -NotePropertyName Status -NotePropertyValue $status -Force
        if (-not $i.PSObject.Properties['Shared']) { $i | Add-Member -NotePropertyName Shared -NotePropertyValue $(if ($i.UsedGB) { 'Drive' } else { '' }) -Force }
        $i | Add-Member -NotePropertyName Copy -NotePropertyValue ($status -like 'OK*') -PassThru -Force
    }
    $script:AllItems = @($rows)
    $script:CopyList = @($rows | Where-Object Copy)
    Show-CheckRows $rows

    # Save the old share list - handy for rollback
    $o.Shares | Export-Csv (Join-Path $OutDir "$old-shares.csv") -NoTypeInformation

    Log "$old has $(@($o.Shares).Count) share(s). IP $($o.IP)."
    if ($o.DFS)  { Log "NOTE: $old has DFS installed ($($o.DFS)). DFS namespaces/replication need extra steps at cutover." }
    if ($o.SMB1) { Log "NOTE: $($o.SMB1) client(s) connect with SMB1. Enable SMB1 on $new if they must keep working." }
    if ($new) { Log "Check done: $(@($rows).Count) item(s) found. Untick anything you don't want copied, then go to 2 Copy." }
    else {
        Log "Planning done. Build the new server with these data drives (same letters):"
        foreach ($v in $o.Volumes | Where-Object DriveLetter -ne 'C') { Log ("   {0}:  {1,-22} size {2} GB, used {3} GB" -f $v.DriveLetter, $v.FileSystemLabel, $v.SizeGB, $v.UsedGB) }
    }
}

# ============================================================ STEP 2: COPY
function Step-AddFolder {
    $in = [Microsoft.VisualBasic.Interaction]::InputBox("Extra folder(s) on $(OldServer) to copy, full paths.`nSeparate several with commas, for example:`n`n   C:\MIS, C:\Scripts", 'Add folder', 'C:\')
    $paths = @($in -split ',' | ForEach-Object { $_.Trim().TrimEnd('\') } | Where-Object { $_ -match '^[A-Za-z]:\\.+' })
    if (-not $paths.Count) { return }
    $bad = @($paths | Where-Object { $_ -match '^[A-Za-z]:\\(Windows|Program Files|Program Files \(x86\)|ProgramData|Users)$' })
    if ($bad.Count) { [void][Windows.Forms.MessageBox]::Show("Not copying system folders: $($bad -join ', ')`nInstall programs on the new server instead."); $paths = @($paths | Where-Object { $_ -notin $bad }) }
    $exists = Invoke-On (OldServer) { param($p) foreach ($x in $p) { [pscustomobject]@{ Path = $x; Ok = (Test-Path $x -PathType Container) } } } @(,$paths)
    foreach ($e in $exists) {
        if ($e.Ok) { if ($e.Path -notin $script:Extra) { $script:Extra += $e.Path }; Log "Added folder $($e.Path)" }
        else { Log "Not found on $(OldServer): $($e.Path)" }
    }
    Step-Check
}

function Step-CopyStart {
    $ticked = @(Get-TickedItems)
    if ($ticked.Count) { $script:CopyList = $ticked }
    if (-not $script:CopyList.Count) { [void][Windows.Forms.MessageBox]::Show('Run step 1 (Check) first, and tick at least one row.'); return }
    if (-not $script:Cred) {
        $script:Cred = Get-Credential -Message "Account the copy runs as on $(NewServer). Needs admin rights on both servers."
        if (-not $script:Cred) { return }
        $lblWho.Text = "Signed in as $($script:Cred.UserName)"
    }
    $items = foreach ($i in $script:CopyList) {
        $robo = "$(Q $i.Source) $(Q $i.Dest) /MIR /COPY:DATSO /DCOPY:DAT /B /MT:32 /R:1 /W:1 /XJ /NP /NFL /NDL " +
                "/XD `$RECYCLE.BIN `"System Volume Information`" DfsrPrivate /LOG:C:\Migration\$($i.Tag).log"
        [pscustomobject]@{ Tag = $i.Tag; Args = $robo }
    }
    $user = $script:Cred.UserName; $pass = $script:Cred.GetNetworkCredential().Password
    Invoke-On (NewServer) {
        param($items, $user, $pass)
        New-Item C:\Migration -ItemType Directory -Force | Out-Null
        foreach ($i in $items) {
            $t = Get-ScheduledTask -TaskName "FSM-Copy-$($i.Tag)" -ErrorAction SilentlyContinue
            if ($t -and $t.State -eq 'Running') { continue }
            $action = New-ScheduledTaskAction -Execute 'robocopy.exe' -Argument $i.Args
            Register-ScheduledTask -TaskName "FSM-Copy-$($i.Tag)" -Action $action -User $user -Password $pass -RunLevel Highest -Force | Out-Null
            Start-ScheduledTask -TaskName "FSM-Copy-$($i.Tag)"
        }
    } @($items, $user, $pass)
    $pass = $null
    Log "Copy started on $(NewServer) for: $(($items.Tag) -join ', '). It keeps running if you close this app."
    Step-CopyRefresh
}

function Step-CopyRefresh {
    if (-not $script:CopyList.Count) {
        # App was reopened or names changed: rebuild the list from the copy tasks already on the new server
        $existing = @(Invoke-On (NewServer) { Get-ScheduledTask -TaskName 'FSM-Copy-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.TaskName -replace '^FSM-Copy-', '' } })
        if (-not $existing.Count) { Log "No copy tasks found on $(NewServer). Use 1 Check, then Start copy."; return }
        Log "Found $($existing.Count) copy task(s) on $(NewServer). Reading sizes from $(OldServer) ..."
        Step-Check
        $script:CopyList = @($script:AllItems | Where-Object { $_.Tag -in $existing })
        $tabs.SelectedIndex = 1
    }
    $tags = @($script:CopyList.Tag); $drives = @($script:CopyList | Where-Object UsedGB | Select-Object -ExpandProperty Drive)
    $info = Invoke-On (NewServer) {
        param($tags, $drives)
        $used = @{}
        foreach ($d in $drives) { $v = Get-Volume -DriveLetter $d -ErrorAction SilentlyContinue; if ($v) { $used[$d] = [math]::Round(($v.Size-$v.SizeRemaining)/1GB) } }
        foreach ($t in $tags) {
            $task = Get-ScheduledTask -TaskName "FSM-Copy-$t" -ErrorAction SilentlyContinue
            $ti   = if ($task) { $task | Get-ScheduledTaskInfo }
            $failed = ''
            $logf = "C:\Migration\$t.log"
            if (Test-Path $logf) {
                $line = Get-Content $logf -Tail 15 | Where-Object { $_ -match '^\s+Files\s*:' } | Select-Object -First 1
                if ($line) { $failed = ($line -split '\s+' | Where-Object { $_ })[6] }
            }
            [pscustomobject]@{ Tag = $t; State = [string]$task.State; LastRun = $ti.LastRunTime; Code = $ti.LastTaskResult; Failed = $failed; UsedGB = $used[$t] }
        }
    } @($tags, $drives)
    $rows = foreach ($i in $script:CopyList) {
        $r = $info | Where-Object Tag -eq $i.Tag
        $status = if (-not $r.State)            { 'Not started' }
                  elseif ($r.State -eq 'Running') { 'COPYING' }
                  elseif ($r.Code -ge 8)          { "DONE WITH ERRORS (code $($r.Code))" }
                  else                            { 'DONE' }
        $pct = if ($i.UsedGB -and $r.UsedGB -ne $null) { '{0:P0}' -f ([double]$r.UsedGB / [math]::Max(1,[double]$i.UsedGB)) } else { '' }
        [pscustomobject]@{ Status = $status; What = $i.What; CopiedGB = $r.UsedGB; TotalGB = $i.UsedGB; Progress = $pct
                           FailedFiles = $r.Failed; LastStarted = $r.LastRun; Log = "\\$(NewServer)\C`$\Migration\$($i.Tag).log" }
    }
    Show-Rows $gridCopy $rows
    $lblCopy.Text = "Last refreshed $(Get-Date -Format 'h:mm:ss tt')"
}

function Step-CopyFailed {
    # Lists every file robocopy could not copy, from the logs on the new server, with a plain-English reason
    $rows = Invoke-On (NewServer) {
        $why = @{ '5' = 'Access denied'; '32' = 'File in use'; '33' = 'File locked'; '225' = 'Blocked by antivirus (virus/unwanted file)'
                  '2' = 'File disappeared during copy'; '3' = 'Path not found'; '206' = 'Path too long'
                  '1392' = 'File is corrupted on the source'; '5010' = 'Thumbs.db / system file (harmless)'; '112' = 'Disk full'; '1232' = 'Network location unreachable (folder is a link to another server?)'; '1920' = 'File cannot be accessed' }
        Get-ChildItem C:\Migration\*.log -ErrorAction SilentlyContinue | ForEach-Object {
            $log = $_
            Select-String -Path $log.FullName -Pattern 'ERROR (\d+) \(0x[0-9A-Fa-f]+\) [^\\]*?([A-Za-z]:\\.*|\\\\.*)$' | ForEach-Object {
                $code = $_.Matches[0].Groups[1].Value
                $path = $_.Matches[0].Groups[2].Value.Trim()
                [pscustomobject]@{ Log = $log.BaseName; Code = $code; Reason = $(if ($why[$code]) { $why[$code] } else { 'Other (see log)' }); File = $path }
            }
        }
    }
    # The same file can be retried and logged more than once; keep one row per file
    $rows = @($rows | Sort-Object Log, File -Unique)
    if (-not $rows.Count) { Log "No failed files in the logs on $(NewServer)."; return }
    Show-Rows $gridCopy ($rows | Select-Object Log, Code, Reason, File)
    $rows | Select-Object Log, Code, Reason, File | Export-Csv (Join-Path $OutDir "$(NewServer)-failed-files.csv") -NoTypeInformation
    foreach ($g in ($rows | Group-Object Reason | Sort-Object Count -Descending)) { Log "   $($g.Count) x $($g.Name)" }
    Log "Failed files: $($rows.Count). Saved to $OutDir\$(NewServer)-failed-files.csv. Click Refresh to go back to progress. The final copy at cutover retries all of these."
}

function Step-CopyStop {
    $tags = @($script:CopyList.Tag)
    Invoke-On (NewServer) { param($tags) foreach ($t in $tags) { Stop-ScheduledTask -TaskName "FSM-Copy-$t" -ErrorAction SilentlyContinue } } @(,$tags)
    Log 'Copy stopped. Click Start copy to carry on - robocopy skips what is already there.'
    Step-CopyRefresh
}

# ============================================================ STEP 3: SHARES
function Get-OldShares {
    Invoke-On (OldServer) {
        Get-SmbShare | Where-Object { -not $_.Special -and $_.ShareType -eq 'FileSystemDirectory' -and $_.Name -ne 'print$' -and $_.Path -notmatch '^C:\\Windows' } | ForEach-Object {
            $acc = Get-SmbShareAccess -Name $_.Name | ForEach-Object { "$($_.AccountName)|$($_.AccessControlType)|$($_.AccessRight)" }
            [pscustomobject]@{
                Name = $_.Name; Path = $_.Path; Description = $_.Description
                ABE = [string]$_.FolderEnumerationMode; Caching = [string]$_.CachingMode
                Access = @($acc | Sort-Object)
                RootSddl = $(if ($_.Path -match '^[A-Za-z]:\\$') { (Get-Acl $_.Path).Sddl } else { '' })
            }
        }
    }
}

function Step-SharesPreview {
    $old = @(Get-OldShares)
    $state = Invoke-On (NewServer) {
        param($names, $paths)
        foreach ($i in 0..($names.Count - 1)) {
            [pscustomobject]@{ Name = $names[$i]; Exists = [bool](Get-SmbShare -Name $names[$i] -ErrorAction SilentlyContinue); PathOk = (Test-Path $paths[$i]) }
        }
    } @(@($old.Name), @($old.Path))
    $rows = foreach ($s in $old) {
        $st = $state | Where-Object Name -eq $s.Name
        $status = if ($s.Path -match '^C:\\DFSRoots') { 'DFS root - recreate with DFS tools' }
                  elseif ($st.Exists)                 { 'Already on new server' }
                  elseif (-not $st.PathOk)            { 'Missing folder on new server - copy first' }
                  else                                { 'Ready to create' }
        [pscustomobject]@{ Status = $status; Share = $s.Name; Path = $s.Path; Permissions = ($s.Access -join '; ')
                           AccessBasedEnum = $s.ABE; OfflineFiles = $s.Caching }
    }
    Show-Rows $gridShares $rows
    Log "Shares preview: $(@($rows | Where-Object Status -eq 'Ready to create').Count) ready to create."
    $script:OldShares = $old
}

function Step-SharesCreate {
    Step-SharesPreview
    $ready = @($gridShares.DataSource.Rows | Where-Object { $_['Status'] -eq 'Ready to create' } | ForEach-Object { $_['Share'] })
    if (-not $ready.Count) { [void][Windows.Forms.MessageBox]::Show('Nothing to create.'); return }
    $ok = [Windows.Forms.MessageBox]::Show("Create these $($ready.Count) share(s) on $(NewServer) with the same permissions?`n`n$($ready -join "`n")", 'Create shares', 'YesNo', 'Question')
    if ($ok -ne 'Yes') { return }
    $defs = @($script:OldShares | Where-Object { $_.Name -in $ready })
    $out = Invoke-On (NewServer) {
        param($defs)
        foreach ($d in $defs) {
            try {
                $note = ''
                if ($d.RootSddl) {
                    try { $acl = Get-Acl $d.Path; $acl.SetSecurityDescriptorSddlForm($d.RootSddl, 'Access'); Set-Acl $d.Path $acl }
                    catch { $note = " (drive-root folder permissions not copied: $($_.Exception.Message))" }
                }
                New-SmbShare -Name $d.Name -Path $d.Path -Description $d.Description -FolderEnumerationMode $d.ABE -CachingMode $d.Caching -FullAccess 'BUILTIN\Administrators' -ErrorAction Stop | Out-Null
                $keepAdmins = $false
                foreach ($a in $d.Access) {
                    $acct, $type, $right = $a.Split('|')
                    if ($acct -eq 'BUILTIN\Administrators' -and $type -eq 'Allow') { $keepAdmins = $true }
                    if ($type -eq 'Deny') { Block-SmbShareAccess -Name $d.Name -AccountName $acct -Force | Out-Null }
                    else { Grant-SmbShareAccess -Name $d.Name -AccountName $acct -AccessRight $right -Force | Out-Null }
                }
                if (-not $keepAdmins) { Revoke-SmbShareAccess -Name $d.Name -AccountName 'BUILTIN\Administrators' -Force | Out-Null }
                "Created $($d.Name)$note"
            } catch { "FAILED $($d.Name): $($_.Exception.Message)" }
        }
    } @(,$defs)
    $out | ForEach-Object { Log $_ }
    Step-SharesPreview
}

# ============================================================ STEP 4: VERIFY
function Step-Verify {
    $old = @(Get-OldShares)
    $oldFacts = Invoke-On (OldServer) {
        param($paths)
            # Permissions as a sorted list of SID|rights|type|inheritance, so order and hidden flags don't count
            function AclKey($path) {
                $a = Get-Acl $path -ErrorAction SilentlyContinue; if (-not $a) { return '' }
                (@($a.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) | ForEach-Object {
                    "$($_.IdentityReference)|$([int]$_.FileSystemRights)|$($_.AccessControlType)|$($_.InheritanceFlags)|$($_.PropagationFlags)" }) | Sort-Object -Unique) -join ';'
            }
        foreach ($p in $paths) {
            $files = @(Get-ChildItem $p -Recurse -File -Depth 2 -ErrorAction SilentlyContinue | Where-Object Length -lt 50MB | Select-Object -First 3)
            [pscustomobject]@{ Path = $p; Top = @(Get-ChildItem $p -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin 'DfsrPrivate','System Volume Information','$RECYCLE.BIN' }).Count
                               Sddl = AclKey $p
                               Files = @($files | ForEach-Object { [pscustomobject]@{ Rel = $_.FullName.Substring($p.TrimEnd('\').Length); Hash = (Get-FileHash $_.FullName).Hash } }) }
        }
    } @(,@($old.Path | Sort-Object -Unique))
    $newFacts = Invoke-On (NewServer) {
        param($old, $oldFacts)
            # Permissions as a sorted list of SID|rights|type|inheritance, so order and hidden flags don't count
            function AclKey($path) {
                $a = Get-Acl $path -ErrorAction SilentlyContinue; if (-not $a) { return '' }
                (@($a.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) | ForEach-Object {
                    "$($_.IdentityReference)|$([int]$_.FileSystemRights)|$($_.AccessControlType)|$($_.InheritanceFlags)|$($_.PropagationFlags)" }) | Sort-Object -Unique) -join ';'
            }
        foreach ($s in $old) {
            $f = $oldFacts | Where-Object Path -eq $s.Path | Select-Object -First 1
            $acc = @(Get-SmbShareAccess -Name $s.Name -ErrorAction SilentlyContinue | ForEach-Object { "$($_.AccountName)|$($_.AccessControlType)|$($_.AccessRight)" } | Sort-Object)
            $match = 0
            foreach ($x in $f.Files) { $h = (Get-FileHash ($s.Path.TrimEnd('\') + $x.Rel) -ErrorAction SilentlyContinue).Hash; if ($h -eq $x.Hash) { $match++ } }
            [pscustomobject]@{ Name = $s.Name; Exists = [bool](Get-SmbShare -Name $s.Name -ErrorAction SilentlyContinue)
                               SamePerms = (($acc -join ';') -eq ($s.Access -join ';'))
                               Top = @(Get-ChildItem $s.Path -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin 'DfsrPrivate','System Volume Information','$RECYCLE.BIN' }).Count
                               SameNtfs = ((AclKey $s.Path) -eq $f.Sddl)
                               Hashes = "$match/$(@($f.Files).Count)" }
        }
    } @($old, $oldFacts)
    $rows = foreach ($s in $old) {
        $n = $newFacts | Where-Object Name -eq $s.Name; $f = $oldFacts | Where-Object Path -eq $s.Path | Select-Object -First 1
        if ($s.Path -match '^C:\\DFSRoots') {
            [pscustomobject]@{ Status = 'DFS ROOT'; Share = $s.Name; Issues = 'Namespace root - moves with the namespace, not copied'; TopLevelOld = $f.Top; TopLevelNew = ''; SampleHashes = '' }
            continue
        }
        $issues = @()
        if (-not $n.Exists)        { $issues += 'share missing' }
        if (-not $n.SamePerms)     { $issues += 'share permissions differ' }
        if (-not $n.SameNtfs)      { $issues += 'folder permissions differ' }
        if ($n.Top -ne $f.Top)     { $issues += "top-level items $($f.Top) vs $($n.Top)" }
        $hm = $n.Hashes.Split('/'); if ($hm[0] -ne $hm[1]) { $issues += 'sample files differ (edited since the copy?)' }
        [pscustomobject]@{ Status = $(if (-not $issues) { 'PASS' } elseif ($n.Exists -and $n.SamePerms) { 'WARN' } else { 'FAIL' })
                           Share = $s.Name; Issues = $issues -join '; '; TopLevelOld = $f.Top; TopLevelNew = $n.Top; SampleHashes = $n.Hashes }
    }
    Show-Rows $gridVerify $rows
    $file = Join-Path $OutDir "$(OldServer)-verify-$(Get-Date -Format yyyyMMdd_HHmm).csv"
    $rows | Export-Csv $file -NoTypeInformation
    Log "Verify done. Saved $file"
}

# ============================================================ STEP 5: CUTOVER
function Get-CutoverText {
    $o = OldServer; $n = NewServer
    $ip = if ($script:OldIP) { $script:OldIP } else { '<old IP - run Check>' }
    $gw = if ($script:OldGW) { $script:OldGW } else { '<gateway - run Check>' }
@"
CUTOVER CHECKLIST   $o ($ip)  ->  $n

BEFORE THE NIGHT
 [ ] Step 2: copy is DONE with 0 (or very few) failed files
 [ ] Step 3: all shares created
 [ ] Step 4: Verify is PASS (WARN on sample files is OK - people are still working)
 [ ] Users told about the maintenance window

ON THE NIGHT
 1. Click "Who's connected" until open documents are 0.
 2. Stop users writing to $o - remove its shares (the list was saved to $OutDir\$o-shares.csv):
      Invoke-Command $o { Get-SmbShare | Where-Object { -not `$_.Special } | Remove-SmbShare -Force }
 3. Click "Final copy" and wait until every row says DONE (minutes - only changes copy).
 4. Rename the old server and shut it down:
      Rename-Computer -ComputerName $o -NewName $o-OLD -DomainCredential (Get-Credential) -Restart
    When it is back, shut it down in Prism. Keep it - it is your rollback.
 5. On $n (Prism console), give it the old IP and the old name:
      Remove-NetIPAddress -InterfaceAlias 'Ethernet Instance 0' -Confirm:`$false
      New-NetIPAddress -InterfaceAlias 'Ethernet Instance 0' -IPAddress $ip -PrefixLength 24 -DefaultGateway $gw
      Rename-Computer -NewName $o -DomainCredential (Get-Credential) -Restart
 6. Test from a PC: open a share, open and save a file, check scanners and anything that maps drives.
 7. Click "Remove copy tasks".

ROLLBACK (if something is wrong)
    Shut down the new server, power on $o-OLD, rename it back to $o, recreate shares from the saved CSV.
"@
}

function Step-WhoIsConnected {
    $r = Invoke-On (OldServer) {
        [pscustomobject]@{
            Users = @(Get-SmbSession | Where-Object { $_.ClientUserName -notlike '*$' }).Count
            Docs  = @(Get-SmbOpenFile | Where-Object { $_.ClientUserName -notlike '*$' -and $_.Path -match '\.\w{2,5}$' }).Count
        }
    }
    Log "$(OldServer): $($r.Users) user session(s), $($r.Docs) open document(s)."
    [void][Windows.Forms.MessageBox]::Show("$($r.Users) user session(s)`n$($r.Docs) open document(s)", "Who's connected to $(OldServer)")
}

function Step-RemoveTasks {
    $tags = @($script:CopyList.Tag)
    Invoke-On (NewServer) { param($tags) foreach ($t in $tags) { Unregister-ScheduledTask -TaskName "FSM-Copy-$t" -Confirm:$false -ErrorAction SilentlyContinue } } @(,$tags)
    Log 'Copy tasks removed. Logs stay in C:\Migration on the new server.'
}

# ============================================================ DFS INVENTORY
# Read-only: every domain namespace with its root servers, and every replication group with its members.
# Runs on the New server if filled in (it needs the DFS Management tools), otherwise on the Old server.
function Show-DfsInventory {
    $target = if (NewServer) { NewServer } else { OldServer }
    $watch  = OldServer
    Log "DFS inventory: reading namespaces and replication groups (on $target) ..."
    # The lookup has to talk to the domain controllers, which a remote session can't do (double hop),
    # so it runs as a one-time scheduled task on the target under the signed-in account.
    if (-not $script:Cred) {
        $script:Cred = Get-Credential -Message "Admin account to run the DFS lookup on $target (DOMAIN\user)"
        if (-not $script:Cred) { return }
        $lblWho.Text = "Signed in as $($script:Cred.UserName)"
    }
    $job = @'
$ErrorActionPreference = 'Continue'
$out = @()
try {
    $dom = (Get-CimInstance Win32_ComputerSystem).Domain
    foreach ($r in @(Get-DfsnRoot -Domain $dom -ErrorAction Stop)) {
        $servers = @(); $state = 'OK'
        try {
            $t = @(Get-DfsnRootTarget -Path $r.Path -ErrorAction Stop)
            $servers = @($t | ForEach-Object { ([string]$_.TargetPath -split '\\')[2] })
            if (@($t | Where-Object { [string]$_.State -ne 'Online' }).Count) { $state = 'Some targets offline' }
        } catch { $state = 'ERROR: ' + ([string]$_.Exception.Message -replace '\s+', ' ') }
        $out += [pscustomobject]@{ Kind = 'Namespace'; Name = [string]$r.Path; Servers = ($servers -join ', '); State = $state }
    }
} catch { $out += [pscustomobject]@{ Kind = 'Namespace'; Name = '(could not list namespaces)'; Servers = ''; State = 'ERROR: ' + $_.Exception.Message } }
try {
    foreach ($g in @(Get-DfsReplicationGroup -DomainName $dom -ErrorAction Stop)) {
        $m = @(Get-DfsrMember -GroupName $g.GroupName -DomainName $dom -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.ComputerName })
        $f = @(Get-DfsReplicatedFolder -GroupName $g.GroupName -DomainName $dom -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.FolderName })
        $out += [pscustomobject]@{ Kind = 'Replication'; Name = "$($g.GroupName)  [folders: $($f -join ', ')]"; Servers = ($m -join ', '); State = [string]$g.State }
    }
} catch { $out += [pscustomobject]@{ Kind = 'Replication'; Name = '(could not list replication groups)'; Servers = ''; State = 'ERROR: ' + $_.Exception.Message } }
$out | Export-Csv C:\Migration\dfs-inventory.tmp -NoTypeInformation -Encoding UTF8
Move-Item C:\Migration\dfs-inventory.tmp C:\Migration\dfs-inventory.csv -Force
'@
    $user = $script:Cred.UserName; $pass = $script:Cred.GetNetworkCredential().Password
    Invoke-On $target {
        param($job, $user, $pass)
        New-Item C:\Migration -ItemType Directory -Force | Out-Null
        Remove-Item C:\Migration\dfs-inventory.csv -ErrorAction SilentlyContinue
        Set-Content C:\Migration\dfs-inventory.ps1 $job -Encoding UTF8
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\Migration\dfs-inventory.ps1'
        Register-ScheduledTask -TaskName 'FSM-DfsInventory' -Action $action -User $user -Password $pass -RunLevel Highest -Force | Out-Null
        Start-ScheduledTask -TaskName 'FSM-DfsInventory'
    } @($job, $user, $pass)
    $pass = $null
    $data = $null
    foreach ($i in 1..90) {      # up to 3 minutes
        Start-Sleep -Seconds 2; [Windows.Forms.Application]::DoEvents()
        $data = Invoke-On $target { if (Test-Path C:\Migration\dfs-inventory.csv) { Import-Csv C:\Migration\dfs-inventory.csv } }
        if ($data) { break }
    }
    Invoke-On $target { Unregister-ScheduledTask -TaskName 'FSM-DfsInventory' -Confirm:$false -ErrorAction SilentlyContinue }
    if (-not $data) { Log "DFS inventory: no result from $target after 3 minutes. Check that the DFS Management tools are installed there."; return }
    $data = foreach ($x in @($data)) {
        $uses = if ((@(([string]$x.Servers) -split ',\s*')) -contains $watch) { 'YES' } else { '' }
        [pscustomobject]@{ Kind = $x.Kind; Name = $x.Name; Servers = $x.Servers; UsesOld = $uses; State = $x.State }
    }
    $rows = @($data | Select-Object Kind, Name, Servers, UsesOld, State | Sort-Object @{Expression={$_.UsesOld -ne 'YES'}}, Kind, Name)
    if (-not $rows.Count) { Log 'No namespaces found. Run it with a server that has the DFS Management tools in New server.'; return }
    $file = Join-Path $OutDir "dfs-inventory-$(Get-Date -Format yyyyMMdd_HHmm).csv"
    $rows | Export-Csv $file -NoTypeInformation
    $ns = @($rows | Where-Object Kind -eq 'Namespace')
    Log "DFS inventory: $($ns.Count) namespaces ($(@($ns | Where-Object UsesOld).Count) use $watch, $(@($ns | Where-Object { $_.State -like 'ERROR*' }).Count) with errors), $(@($rows | Where-Object Kind -eq 'Replication').Count) replication groups. Saved $file"

    $w = New-Object Windows.Forms.Form; $w.Text = "DFS inventory - rows marked YES use $watch"; $w.Size = New-Object Drawing.Size(1100, 650); $w.StartPosition = 'CenterParent'
    $g = New-Object Windows.Forms.DataGridView; $g.Dock = 'Fill'; $g.ReadOnly = $true; $g.AllowUserToAddRows = $false; $g.RowHeadersVisible = $false
    $g.BackgroundColor = 'White'; $g.AutoSizeColumnsMode = 'AllCells'; $w.Controls.Add($g)
    $w.Add_Shown({
        Show-Rows $g $rows
        foreach ($r in $g.Rows) {
            $st = [string]$r.Cells['State'].Value
            if ($st -like 'ERROR*') { $r.DefaultCellStyle.BackColor = [Drawing.Color]::FromArgb(248,215,218) }
            elseif ([string]$r.Cells['UsesOld'].Value -eq 'YES') { $r.DefaultCellStyle.BackColor = [Drawing.Color]::FromArgb(255,243,205) }
        }
    })
    [void]$w.ShowDialog($form)
}

# ============================================================ FIND FREE IP
# Free = no ping reply AND no DNS name (reverse lookup). Uses .NET only, so it works even
# when PowerShell modules like DnsClient won't load.
function Find-FreeIP {
    $guess = ''
    try {
        $src = if (OldServer) { [Net.Dns]::GetHostAddresses((OldServer)) } else { [Net.Dns]::GetHostAddresses($env:COMPUTERNAME) }
        $v4 = $src | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
        if ($v4) { $guess = ($v4.ToString() -split '\.')[0..2] -join '.' }
    } catch { }
    $in = [Microsoft.VisualBasic.Interaction]::InputBox("Subnet and range to scan.`nFormat:  first-three-octets  start-end`n`nExample:  10.0.5  200-250", 'Find free IP', "$guess 200-250")
    if (-not $in.Trim()) { return }
    if ($in.Trim() -notmatch '^(\d+\.\d+\.\d+)\s+(\d+)\s*-\s*(\d+)$') { [void][Windows.Forms.MessageBox]::Show('Use the format:  10.0.5  200-250'); return }
    $net = $Matches[1]; $a = [int]$Matches[2]; $b = [int]$Matches[3]
    $form.Cursor = 'WaitCursor'; [Windows.Forms.Application]::DoEvents()
    try {
        Log "Find free IP: scanning $net.$a - $net.$b (ping + DNS) ..."
        # Async pings inside a window deadlock unless the window's sync context is removed while they run
        $ctx = [Threading.SynchronizationContext]::Current
        [Threading.SynchronizationContext]::SetSynchronizationContext($null)
        $rows = foreach ($i in $a..$b) {
            $ip = "$net.$i"
            [pscustomobject]@{ IP = $ip; Ping = (New-Object Net.NetworkInformation.Ping).SendPingAsync($ip, 500); Dns = [Net.Dns]::GetHostEntryAsync($ip) }
        }
        try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($rows.Ping), 5000) } catch { }
        try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($rows.Dns), 8000) } catch { }
        [Threading.SynchronizationContext]::SetSynchronizationContext($ctx)
        $free = @(); $used = @()
        foreach ($r in $rows) {
            $alive = $r.Ping.Status -eq 'RanToCompletion' -and $r.Ping.Result.Status -eq 'Success'
            $name = ''
            if ($r.Dns.Status -eq 'RanToCompletion' -and $r.Dns.Result.HostName -and $r.Dns.Result.HostName -ne $r.IP) { $name = $r.Dns.Result.HostName }
            if ($alive -or $name) { $used += "$($r.IP)  " + $(if ($name) { $name } else { '(answers ping, no DNS name)' }) }
            else { $free += $r.IP }
        }
        foreach ($u in $used) { Log "   taken  $u" }
        if ($free.Count) {
            Log "FREE: $($free -join ', ')"
            [void][Windows.Forms.MessageBox]::Show("Free (no ping reply, no DNS name):`n`n$(($free | Select-Object -First 10) -join "`n")`n`nTaken addresses are listed in the log.`nAlso make sure nobody has just reserved one.", 'Find free IP')
        } else { Log 'No free addresses in that range.'; [void][Windows.Forms.MessageBox]::Show('No free addresses in that range.', 'Find free IP') }
    } finally { if ($ctx) { [Threading.SynchronizationContext]::SetSynchronizationContext($ctx) }; $form.Cursor = 'Default' }
}

# ============================================================ WINDOW
$form = New-Object Windows.Forms.Form
$form.Text = 'File Server Migration Assistant'
$form.Size = New-Object Drawing.Size(1150, 760)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object Drawing.Font('Segoe UI', 9)

# --- top: server names
$top = New-Object Windows.Forms.Panel
$top.Dock = 'Top'; $top.Height = 50; $top.BackColor = [Drawing.Color]::FromArgb(31,56,100)
function Add-Label($text, $x) { $l = New-Object Windows.Forms.Label; $l.Text = $text; $l.ForeColor = 'White'; $l.AutoSize = $true; $l.Location = New-Object Drawing.Point($x, 16); $top.Controls.Add($l) }
function Add-Box($x) { $t = New-Object Windows.Forms.TextBox; $t.Width = 170; $t.Location = New-Object Drawing.Point($x, 13); $top.Controls.Add($t); $t }
Add-Label 'Old server:' 12;  $txtOld = Add-Box 85
$txtOld.Add_TextChanged({ $script:Extra = @(); $script:CopyList = @() })
Add-Label 'New server:' 270; $txtNew = Add-Box 345
$btnSign = New-Object Windows.Forms.Button; $btnSign.Text = 'Sign in...'; $btnSign.Location = New-Object Drawing.Point(535, 11); $btnSign.Width = 90
$btnSign.FlatStyle = 'Flat'; $btnSign.ForeColor = 'White'; $top.Controls.Add($btnSign)
$btnIP = New-Object Windows.Forms.Button; $btnIP.Text = 'Find free IP'; $btnIP.Location = New-Object Drawing.Point(635, 11); $btnIP.Width = 100
$btnIP.FlatStyle = 'Flat'; $btnIP.ForeColor = 'White'; $top.Controls.Add($btnIP)
$btnIP.Add_Click({ try { Find-FreeIP } catch { Log "Find free IP failed: $($_.Exception.Message)" } })
$lblWho = New-Object Windows.Forms.Label; $lblWho.ForeColor = 'White'; $lblWho.AutoSize = $true; $lblWho.Location = New-Object Drawing.Point(750, 16)
$lblWho.Text = "Using your Windows login ($env:USERNAME)"; $top.Controls.Add($lblWho)

# --- tabs
$tabs = New-Object Windows.Forms.TabControl; $tabs.Dock = 'Fill'
function New-Step($title, $help, $buttons) {
    $page = New-Object Windows.Forms.TabPage; $page.Text = $title; $page.Padding = New-Object Windows.Forms.Padding(8)
    $grid = New-Object Windows.Forms.DataGridView
    $grid.Dock = 'Fill'; $grid.ReadOnly = $true; $grid.AllowUserToAddRows = $false; $grid.RowHeadersVisible = $false
    $grid.BackgroundColor = 'White'; $grid.Add_DataBindingComplete({ Paint-Status $this })
    $bar = New-Object Windows.Forms.FlowLayoutPanel; $bar.Dock = 'Top'; $bar.Height = 40
    foreach ($b in $buttons) {
        $btn = New-Object Windows.Forms.Button; $btn.Text = $b[0]; $btn.Height = 30; $btn.Width = [Math]::Max(110, $b[0].Length * 8)
        $btn.Add_Click($b[1]); $bar.Controls.Add($btn)
    }
    $lbl = New-Object Windows.Forms.Label; $lbl.Dock = 'Top'; $lbl.Height = 40; $lbl.Text = $help
    $page.Controls.Add($grid); $page.Controls.Add($bar); $page.Controls.Add($lbl)
    $tabs.TabPages.Add($page)
    @{ Grid = $grid; Bar = $bar }
}

$s1 = New-Step '1  Check' 'Compares the two servers: which drives and folders to copy, and whether the new server has room. Leave New server empty to just plan a new build. Nothing is changed. Use Add folder for anything on C: that is not shared.' @(
    @('Run check', { Busy -OldOnly { Step-Check } }), @('Add folder...', { Busy -OldOnly { Step-AddFolder } }))
$s2 = New-Step '2  Copy' 'Copies each drive with robocopy (permissions included). It runs on the new server, so it keeps going if you close this app. Run it again any time to copy only what changed.' @(
    @('Start copy', { Busy { Step-CopyStart } }), @('Refresh', { Busy { Step-CopyRefresh } }), @('Failed files', { Busy { Step-CopyFailed } }), @('Stop', { Busy { Step-CopyStop } }))
$s3 = New-Step '3  Shares' 'Recreates the old shares on the new server with the same permissions, access-based enumeration and offline-files settings.' @(
    @('Preview', { Busy { Step-SharesPreview } }), @('Create shares', { Busy { Step-SharesCreate } }))
$s4 = New-Step '4  Verify' 'Checks every share: exists, same share and folder permissions, same number of top-level items, and sample files are identical.' @(
    ,@('Run verify', { Busy { Step-Verify } }))

$gridCheck = $s1.Grid; $gridCopy = $s2.Grid; $gridShares = $s3.Grid; $gridVerify = $s4.Grid
$lblCopy = New-Object Windows.Forms.Label; $lblCopy.AutoSize = $true; $lblCopy.Margin = New-Object Windows.Forms.Padding(12,8,0,0)
$chkAuto = New-Object Windows.Forms.CheckBox; $chkAuto.Text = 'Auto-refresh every minute'; $chkAuto.AutoSize = $true; $chkAuto.Checked = $true; $chkAuto.Margin = New-Object Windows.Forms.Padding(12,7,0,0)
$s2.Bar.Controls.Add($chkAuto); $s2.Bar.Controls.Add($lblCopy)

# Cutover tab: checklist + three buttons
$p5 = New-Object Windows.Forms.TabPage; $p5.Text = '5  Cutover'; $p5.Padding = New-Object Windows.Forms.Padding(8)
$txtCut = New-Object Windows.Forms.TextBox; $txtCut.Multiline = $true; $txtCut.ReadOnly = $true; $txtCut.ScrollBars = 'Vertical'
$txtCut.Dock = 'Fill'; $txtCut.Font = New-Object Drawing.Font('Consolas', 10); $txtCut.BackColor = 'White'
$bar5 = New-Object Windows.Forms.FlowLayoutPanel; $bar5.Dock = 'Top'; $bar5.Height = 40
foreach ($b in @(@("Who's connected", { Busy { Step-WhoIsConnected } }), @('DFS inventory', { Busy -OldOnly { Show-DfsInventory } }), @('Final copy', { Busy { Step-CopyStart; $tabs.SelectedIndex = 1 } }), @('Remove copy tasks', { Busy { Step-RemoveTasks } }))) {
    $btn = New-Object Windows.Forms.Button; $btn.Text = $b[0]; $btn.Height = 30; $btn.Width = 140; $btn.Add_Click($b[1]); $bar5.Controls.Add($btn)
}
$p5.Controls.Add($txtCut); $p5.Controls.Add($bar5); $tabs.TabPages.Add($p5)
$tabs.Add_SelectedIndexChanged({ if ($tabs.SelectedIndex -eq 4) { $txtCut.Text = (Get-CutoverText) -replace "`r?`n", "`r`n" } })

# --- log at the bottom
$logBox = New-Object Windows.Forms.TextBox; $logBox.Multiline = $true; $logBox.ReadOnly = $true; $logBox.ScrollBars = 'Vertical'
$logBox.Dock = 'Bottom'; $logBox.Height = 150; $logBox.Font = New-Object Drawing.Font('Consolas', 9)

$form.Controls.Add($tabs); $form.Controls.Add($logBox); $form.Controls.Add($top)

# --- events
$btnSign.Add_Click({
    $c = Get-Credential -Message 'Admin account for both servers (DOMAIN\user)'
    if ($c) { $script:Cred = $c; $lblWho.Text = "Signed in as $($c.UserName)"; Log "Signed in as $($c.UserName)" }
})
$timer = New-Object Windows.Forms.Timer; $timer.Interval = 60000
$timer.Add_Tick({ if ($chkAuto.Checked -and $tabs.SelectedIndex -eq 1 -and $script:CopyList.Count) { try { Step-CopyRefresh } catch { Log "Refresh failed: $($_.Exception.Message)" } } })
$form.Add_Shown({ $timer.Start(); Log 'Enter the old and new server names, then start with 1 Check.'; Log "Reports are saved to $OutDir" })

[void]$form.ShowDialog()
