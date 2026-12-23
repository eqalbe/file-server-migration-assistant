<#
.SYNOPSIS
    Finds free IPv4 addresses on a subnet: nothing answers ping and DNS has no name for it.

.EXAMPLE
    .\Find-FreeIP.ps1
    Scans .200-.250 on this PC's own subnet.

.EXAMPLE
    .\Find-FreeIP.ps1 -Subnet 10.0.5 -Start 100 -End 150 -Count 3

.EXAMPLE
    .\Find-FreeIP.ps1 -Subnet 10.0.5 -Like FILESRV01
    Also reads the gateway and DNS servers from FILESRV01 and prints ready-to-type commands
    for a new server's console.

.NOTES
    "Free" means no reply and no DNS record. A device with ping blocked and no DNS name
    would look free, so check your IPAM or DHCP scope too if you have one.
#>
param(
    [string]$Subnet,            # first three octets, e.g. 192.168.10  (default: this PC's subnet)
    [int]$Start = 200,
    [int]$End = 250,
    [int]$Count = 5,            # how many free addresses to show
    [string]$Like,              # optional: server to copy gateway and DNS from
    [int]$TimeoutMs = 400
)

if (-not $Subnet) {
    $mine = (Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1).IPv4Address.IPAddress
    $Subnet = ($mine -split '\.')[0..2] -join '.'
}
Write-Host "Scanning $Subnet.$Start - $Subnet.$End ..." -ForegroundColor Cyan

# Ping everything at once (fast), then check DNS only for the ones that didn't answer
$pings = foreach ($i in $Start..$End) {
    [pscustomobject]@{ IP = "$Subnet.$i"; Task = (New-Object System.Net.NetworkInformation.Ping).SendPingAsync("$Subnet.$i", $TimeoutMs) }
}
try { [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($pings.Task)) } catch { }

$free = foreach ($p in $pings) {
    $alive = $p.Task.Status -eq 'RanToCompletion' -and $p.Task.Result.Status -eq 'Success'
    if ($alive) { continue }
    if (Resolve-DnsName $p.IP -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue) { continue }
    $p.IP
}
$free = @($free | Select-Object -First $Count)

if (-not $free.Count) { Write-Host "No free addresses found in that range." -ForegroundColor Yellow; return }
Write-Host "Free: $($free -join ', ')" -ForegroundColor Green

if ($Like) {
    $cfg = Invoke-Command -ComputerName $Like -ScriptBlock {
        $c = Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1
        [pscustomobject]@{
            GW     = $c.IPv4DefaultGateway.NextHop
            Prefix = (Get-NetIPAddress -InterfaceIndex $c.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).PrefixLength
            DNS    = ($c.DNSServer | Where-Object AddressFamily -eq 2).ServerAddresses -join ','
        }
    }
    Write-Host ""
    Write-Host "Settings copied from $($Like): gateway $($cfg.GW), /$($cfg.Prefix), DNS $($cfg.DNS)"
    Write-Host "Type these into the new server's console (check the adapter name with Get-NetAdapter):" -ForegroundColor Cyan
    "New-NetIPAddress -InterfaceAlias 'Ethernet Instance 0' -IPAddress $($free[0]) -PrefixLength $($cfg.Prefix) -DefaultGateway $($cfg.GW)"
    "Set-DnsClientServerAddress -InterfaceAlias 'Ethernet Instance 0' -ServerAddresses $($cfg.DNS)"
}
