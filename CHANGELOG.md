# Changelog

## 1.7.2
- Verify: top-level counts ignore DfsrPrivate, System Volume Information and $RECYCLE.BIN (the copy skips them on purpose), so DFS Replication folders no longer show "N vs N-1"

## 1.7.1
- Fixed: DFS inventory came back empty or failed with "Value cannot be null". The lookup now runs as a one-time scheduled task on the server (same way as the copy), avoiding the remote-session double hop
- Fixed: Cutover checklist showed as one long line
- Errors now log the line they came from, to make problems easier to report

## 1.7
- **DFS inventory** button (5 Cutover tab): read-only list of every domain namespace with its root servers and every replication group with its members. Rows that use the old server are highlighted, broken namespaces in red. Saved as CSV

## 1.6.2
- Check: a drive that is already copied shows OK (already copied) instead of "Not enough space"

## 1.6.1
- Verify: folder permissions are compared entry by entry (by SID), so a different order or hidden flags no longer show as a difference
- Verify: shares that point at the same folder no longer show false warnings ("1 1 vs 1")
- Verify: DFS namespace roots show as DFS ROOT instead of FAIL

## 1.6
- **Failed files** button on the Copy tab: lists every file robocopy could not copy, with the reason in plain English (in use, access denied, antivirus, path too long...), and saves it as a CSV

## 1.5
- **Refresh works after reopening the app:** it finds the copy tasks already running on the new server, so you only need the two server names and Refresh

## 1.4.1
- Fixed: Find free IP froze the window (async ping deadlock). Scan now finishes in about 10 seconds and can never hang

## 1.4
- **Find free IP** button (top bar): scans a range for addresses with no ping reply and no DNS name, using .NET only so it works even when PowerShell modules fail to load. Taken addresses are listed in the log with their names

## 1.3
- **Planning mode:** run Check with only the old server filled in to see every drive with its size and used space, before the new server exists
- New **SizeGB** column on the Check tab

## 1.2
- Check lists **every top-level folder on C:** (except Windows and system folders) plus every data drive, each with a **Copy** checkbox. Untick what you don't need; Start copy copies only ticked rows
- New **Shared** column shows which folders hold shares

## 1.1
- **Add folder...** on the Check tab: copy any extra folder (for example C:\MIS) as well as data drives and shared folders. A folder replaces smaller items inside it; system folders are refused

## 1.0.2
- Plain-English hints for the two most common errors: access denied (use Sign in with an admin account) and server not reachable

## 1.0.1
- Ignore the built-in print$ share and anything under C:\Windows (it was listed as a folder to copy)

## 1.0
- Five tabs: Check, Copy, Shares, Verify, Cutover
- Copy runs as a scheduled task on the new server, with progress and failed-file counts
- Shares recreated with permissions, access-based enumeration and offline-files settings
- Verify compares share and folder permissions, top-level counts and sample file hashes
- Cutover checklist with the server's own IP and gateway filled in
