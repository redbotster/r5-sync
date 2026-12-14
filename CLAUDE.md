# R5 Sync — notes for AI agents

Swift package (no Xcode needed): `Sources/R5Sync/`. Build with `./build.sh --install`.
Files: `SyncEngine.swift` (discovery, planning, copy and verify), `Sources.swift` (camera via
ImageCaptureCore, card via file system), `ControlServer.swift` (localhost HTTP API),
`CLI.swift` (entry point and `r5sync` CLI), `App.swift` (SwiftUI), `USBProbe.swift` (IOKit).
Library (post-import): `Library/` (catalog, thumbnails, curation, develop, Claude client, assistant)
and `UI/` (library grid, viewer, sheets).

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

## Library and AI
```sh
r5sync library --json                         # counts + job state
r5sync photos --filter best --json            # records: path, auto verdict, score, flag, ai note, caption, tags, edits
r5sync search "blue dress" --json
r5sync curate [--ai --yes]                    # on-device curation; --ai uses Claude (costs money)
r5sync flag pick|hidden|clear PATH...
r5sync export --filter picks --size 2048
r5sync edit --preset "Warm film" PATH... --yes  # new copies in DAY/Edits/ + recipe .json
r5sync ask "…"                                 # in-app Claude assistant with library tools
```
- Paths are library-relative: `2026-12-12/4P0A6014.CR3`. Originals are never modified.
- `POST /library/render {"path", "recipe"}` applies an explicit recipe for free (no Claude call).
  Recipe keys: exposure (EV), temperature (K shift, + warmer), tint (+ magenta), contrast, highlights,
  shadows, whites, blacks, vibrance, saturation (−100…100), clarity, sharpening, noiseReduction,
  vignette (0…100), straighten (°), crop {x,y,width,height} normalized top-left.
- `POST /ai/ui {"tab":"library","snapshot":"/tmp/x.png"}` saves a PNG of the window, to check the UI.
- Library jobs run one at a time (409 if busy); poll `GET /library` until `job` is null.
- `r5sync mcp` is an MCP stdio server (same tools as the API). `r5sync sync --to nas` copies straight to the NAS.
- `POST /ai/ui {"nav":"import"|"c:best"|"d:2026-12-12"}` navigates; `{"open":PATH}` / `{"close":true}` drive the viewer;
  `{"zoom":"actual"|"fit"|"in"|"out"}` and `{"step":1|-1}` zoom and flip (zoom carries over when stepping).
- The catalog is SQLite (`.r5sync/catalog.sqlite`, or under ~/Library/Caches/R5Sync for a NAS library); an old
  `catalog.json` is migrated on first open and kept as `catalog-v1.json`. Don't edit the database while the app runs.
- `r5sync export --to DIR` exports anywhere and uses each photo's newest edit unless `--originals`.
- `POST /library/scenes {"folder"}` names scenes with Claude (≈ $0.03); `GET /library/scenes` reads them.
- Paid actions: the CLI refuses non-interactive spends over $0.50 without `--yes`.

## Backups, safety, sharing
```sh
r5sync safe --json        # per card: safe_to_format, on_mac, on_nas, missing
r5sync verify [--nas]     # SHA-256 vs import fingerprints (.r5sync/checksums.json)
r5sync backup             # NAS + extra folders now;  r5sync config --backup-add DIR [--jpegs]
r5sync person PATH [--name N] --json   # face-similar photos (on-device, free)
r5sync gphotos --album NAME TARGETS    # needs Google sign-in in Settings → Sharing
r5sync rate 0-5 PATH...  |  r5sync paste --from EDIT TARGETS  |  r5sync edit --economy (Batch API, half price)
```
- API: `GET /safety` (`?refresh=1`), `POST /verify {"nas"}` + `GET /verify`, `POST /backup`,
  `POST /library/person {"path","name"}` + `GET /library/person`, `POST /library/google-photos {"album",targets}`,
  `POST /library/location {"location":"local"|"nas"}` (browse the NAS; its cache lives in ~/Library/Caches/R5Sync).
- `/config` also takes `extra_backups:[{path,mode:"everything"|"jpegs",enabled}]`, `verify_checksums`, `notifications`.
- `ANTHROPIC_API_KEY` in the app's environment overrides the Keychain key (no prompt); useful for testing after a rebuild.
- Tests: `swift test` (Swift Testing; no Xcode needed).

## Gotchas
- NAS mirror = `destination` → share, matched by relative path and size. Sync results carry a `nas` object.
- After rebuilding, reinstall and relaunch the app. The identifier-based signature keeps the
  privacy grant, but if a prompt appears the user must click Allow.
- Reinstalling kills a running sync. Check `r5sync progress` first.
- A sync is resumable: rerunning skips files that are already complete.

## Card safety, shoots, looks, galleries
```sh
r5sync issues | r5sync retry          # empty-on-card / failed files; retry only failures
r5sync check --card NAME --json       # SHA-256 every Mac/NAS copy vs the card (long; required before format)
r5sync format --card NAME --confirm NAME   # destructive — never run it unless the user explicitly asks
r5sync shoots [--name] | r5sync review | r5sync search Q --everywhere
r5sync looks PATH [--hint T] → r5sync looks PATH --adopt N [--save-as NAME]
r5sync edit ... --sample → r5sync approve [--now|--discard];  r5sync edit --preset P --scene PATH
r5sync gallery --filter picks --title T [--to DIR];  r5sync update
```
- API: `GET /issues`, `POST /retry`, `POST /check {"source"}`, `GET /check?source=`, `POST /format {"source","confirm"}`,
  `GET /library/shoots`, `POST /library/shoots/name|rename`, `GET /library/review`, `GET /library/search?everywhere=1&q=`,
  `POST /library/edit-scene`, `POST /library/variants` (waits, returns looks) + `/library/variants/adopt {"index","preset_name"}`,
  `POST /library/edit {"sample":true}` + `GET /library/edit/pending` + `POST /library/edit/approve {"economy"|"discard"}`,
  `POST /library/gallery {"title","destination",targets}`, `GET /update`, `POST /update/check`.
- The MCP server deliberately has no format tool: formatting is for the person, in the app or CLI.
- Presets saved from looks carry a `recipe`; applying one is free (no Claude call).

## Enhance (restoration)
```sh
r5sync enhance [--cloud] [--strength auto|light|medium|strong] [--fast] [--faces] [--no-ai|--no-plan|--no-check] [--raw] TARGETS [--yes]
r5sync models [--download|--remove] [--token -] [--cloud-model owner/name]
```
- API: `POST /library/enhance {targets, provider:"mac"|"cloud", strength, quality:"best"|"fast", faces, plan, check, look,
  from_raw, estimate_only}`, `GET|POST /library/enhance/models`, `POST /config/enhance {"replicate_token","cloud_model"}`.
  MCP tool `enhance_photos`. Output: `DAY/Edits/<name>-enhancedN.jpg` + sidecar (`kind:"enhance"`, plan, check).
- On this Mac ≈ 2 min/45 MP photo (best) on the 2019 Intel MacBook; runs as a library job (poll `GET /library`).
- Models (Core ML) come from the GitHub release `models-v1`; rebuild with `tools/convert_models.py`.
- Enhance edits have no re-renderable recipe (the restoration isn't a slider); the viewer hides the slider panel for them.
- `POST /ai/ui {"scroll_test":8000,"frames":120}` scrolls the library grid and returns per-frame times (avg/p50/p90 ms);
  use it to check scrolling performance (≈ 6 ms p50 on the 3,600-photo NAS library). The grid is AppKit
  (`UI/PhotoGrid.swift`, NSCollectionView hosting SwiftUI `ThumbCell`s); don't put `.help` or gestures in cells.
- Google Photos setup: `GET /google`, `POST /google {"client_id","client_secret"} | {"sign_in":true,"open":false}` (returns
  sign_in_url) `| {"redirect_url":"http://127.0.0.1:…?code=…"}` (finish a consent done on another device) `| {"sign_out":true}`.
- `POST /ai/ui {"sheet":"enhance"|"edit"|"none"}` opens or closes the viewer's sheets (for screenshots).
