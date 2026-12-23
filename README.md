# File Server Migration Assistant

A one-window PowerShell app that moves a Windows file server to a new server, step by step. It keeps the same share names and permissions, and the new server can take over the old server's name and IP so users never notice.

Built while replacing Windows Server 2016 file servers with fresh Server 2022 VMs.

## The five steps

| Tab | What it does | Changes anything? |
|---|---|---|
| **1 Check** | Lists the old server's data drives and any shared folders on C: (use **Add folder...** for anything else, such as unshared folders on C:), checks the new server has the same drive letters and enough space, and flags DFS and SMB1 | No |
| **2 Copy** | Starts **robocopy** for each drive (permissions and owners included) as a **scheduled task on the new server**, so it keeps running if you close the app. Shows progress and failed-file counts. Click again later to copy only what changed | Copies to the new server |
| **3 Shares** | Recreates every share on the new server with the same share permissions, access-based enumeration and offline-files setting | Creates shares on the new server |
| **4 Verify** | For every share: exists, same share permissions, same folder permissions, same number of top-level items, and sample files hash-identical | No |
| **5 Cutover** | A checklist with the exact commands for the night: who's connected, final copy, rename the old server, give the new one the old IP and name, test, rollback | Guided |

The old server is only read from until cutover night.

## Requirements

- Windows PowerShell 5.1 on an admin PC
- WinRM to both servers
- An account with admin rights on both servers
- The new server already built, joined to the domain, with the same drive letters as the old one

## Use it

1. Copy the `src` folder to your admin PC and unblock it:
   ```powershell
   Get-ChildItem .\src | Unblock-File
   ```
2. Double-click `src\Launch.cmd`.
3. Type the **old** and **new** server names.
4. Work through the tabs from left to right.

Reports (share list backup, verify results) are saved to `Documents\FileServerMigration`.

## How the copy works

For each drive, the app registers a scheduled task named `FSM-Copy-<drive>` on the new server that runs:

```
robocopy \\OLD\H$ H:\ /MIR /COPY:DATSO /DCOPY:DAT /B /MT:32 /R:1 /W:1 /XJ /NP /NFL /NDL /XD $RECYCLE.BIN "System Volume Information" DfsrPrivate /LOG:C:\Migration\H.log
```

- `/B` backup mode gets past folders only their owner can open (folder redirection)
- `/MIR` makes the destination match the source, so re-running copies only changes
- Running on the new server avoids the PowerShell double-hop problem and keeps data off your PC's network link
- Antivirus blocking a file shows as `ERROR 225`, and that file is skipped (that's usually malware in a Downloads folder)

## Extra tools

- **`tools/Find-FreeIP.ps1`**: finds free IP addresses on a subnet (no ping reply, no DNS name), and with `-Like <server>` prints ready-to-type IP and DNS commands for a new server's console, copied from an existing server.

## Not covered

- **DFS namespaces and DFS Replication:** the app flags them, but moving namespace roots or replication members needs DFS tools
- Printers, local users, and applications installed on the server

## License

MIT
