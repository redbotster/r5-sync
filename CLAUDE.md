# R5 Sync — notes for AI agents

Swift package (no Xcode needed): `Sources/R5Sync/`. Build with `./build.sh --install`.
Files: `SyncEngine.swift` (discovery, planning, copy and verify), `Sources.swift` (camera via
ImageCaptureCore, card via file system), `ControlServer.swift` (localhost HTTP API),
`CLI.swift` (entry point and `r5sync` CLI), `App.swift` (SwiftUI), `USBProbe.swift` (IOKit).

## Driving the app
The GUI app holds the macOS camera permission, so **always go through the app**: the CLI and API
both talk to it, and the CLI launches it in the background if needed.

```sh
r5sync status --json                 # sources, files, new_files/new_bytes, diagnosis, settled
r5sync sync --since 48h --json       # NDJSON progress lines; last line {"type":"result",...}
r5sync progress --json | r5sync cancel | r5sync log -n 50
r5sync config --range last48h --dest ~/Pictures/R5 --by-date --auto-sync off
r5sync diagnose --json               # raw USB bus vs. what the app can see
r5sync nas --json                    # mirror the local library to the NAS now
r5sync config --nas-url "smb://diskstation.local/R5%20Sync" --nas on   # or --nas-url "/Volumes/R5 Sync"
```
Exit codes: 0 ok, 1 some files failed, 2 no source/error, 3 already syncing, 64 bad usage.

HTTP API (127.0.0.1:48751, JSON):
- `GET /status` (`?since=48h` adds a preview_range), `GET /progress`, `GET /log?n=100`
- `POST /sync` with optional body `{"since":"48h"|"7d"|"2026-12-10"|ISO-8601, "until":...}`
- `POST /nas` mirrors to the NAS now. `GET /status` includes `nas` (enabled, share_url, mounted_at, last_result).
- `POST /cancel`, `POST /rescan`
- `POST /config` with `{"destination":..., "organize_by_date":bool, "auto_sync":bool, "range_preset":"all|last24h|last48h|last7d", "nas_url":"smb://host/Share" | "/Volumes/Share/sub" | "", "nas_subpath":"...", "nas_enabled":bool}`

## Gotchas
- NAS mirror = `destination` → share, matched by relative path and size. Sync results carry a `nas` object.
- After rebuilding, reinstall and relaunch the app. The identifier-based signature keeps the
  privacy grant, but if a prompt appears the user must click Allow.
- Reinstalling kills a running sync. Check `r5sync progress` first.
- A sync is resumable: rerunning skips files that are already complete.
