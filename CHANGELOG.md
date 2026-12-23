# Changelog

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
