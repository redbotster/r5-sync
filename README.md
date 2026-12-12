# R5 Sync

**A reliable photo importer and AI-assisted culling and editing library for the Canon EOS R5 on macOS.**

Image Capture and EOS Utility can fail silently: a transfer starts, stalls, and leaves a folder of
**0-byte `.CR3` files**. R5 Sync is a native SwiftUI app that does one job: get every photo off
the camera or card, verified and in date folders, and optionally mirrored to a NAS. You can run it
by clicking a button, from the command line, or from an AI agent through a local JSON API.

After the import, the **Library** tab helps you get through a shoot fast. It builds instant thumbnails,
hides blurry and unusable frames, groups bursts and picks the best of each, and **Claude** can edit
photos (always into new copies), caption them, or act on plain-English requests like *"give my picks
a warm film look and export them at 2048 px"*.

> Built for the EOS R5, but nothing in it is R5-specific. It works with any PTP camera macOS can
> see, and any card with a `DCIM` folder.

---

## Contents
- [Features](#features)
- [How it works](#how-it-works)
- [Install](#install)
- [Using the app](#using-the-app)
- [Command line](#command-line)
- [HTTP API (for scripts and AI agents)](#http-api-for-scripts-and-ai-agents)
- [NAS backup](#nas-backup)
- [Library: curate, edit, export](#library-curate-edit-export)
- [AI features (Claude)](#ai-features-claude)
- [MCP server](#mcp-server)
- [Troubleshooting](#troubleshooting): read this if Image Capture gives you 0-byte files
- [Project layout](#project-layout)
- [FAQ](#faq)

---

## Features

| | |
|---|---|
| ✅ **Verified copies** | Every file downloads to a hidden staging folder and its size is checked against the camera's. Only then is it moved into place. Nothing half-written ever appears in your library. |
| 🔁 **Retries and stall detection** | A transfer with no data for 30 s is cancelled and retried (4 tries, with backoff). After 3 failures in a row it stops and tells you why, instead of grinding on for hours. |
| ⏭️ **Incremental** | Files already in your library (same name and size) are skipped, so you can stop and rerun at any time. Canon's counter rollover (two different `IMG_0001.CR3`s) is kept as `IMG_0001 (2).CR3`. |
| 📅 **Date filter** | All photos, the last 24 h / 48 h / 7 days, or a custom range. Handy for grabbing a day's shoot from a full card. |
| 🗂️ **Date folders** | `~/Pictures/R5/2026-12-12/…` (optional). File timestamps are set to the capture time. |
| 💳 **Card readers** | Any mounted volume with a `DCIM` folder is a source and is read directly from the file system. That's faster than PTP and unaffected when the camera's USB stack misbehaves. |
| 🗄️ **NAS backup** | Mirrors your library to an SMB/AFP share (Synology, QNAP, macOS, …) after each sync. It's verified, never deletes anything, and mounts the share using Keychain credentials if needed. |
| 🩺 **Diagnosis** | Tells "camera not plugged in" apart from "camera on USB but macOS won't talk to it", and warns when the link is running at USB 2.0 speed. |
| 💽 **Free-space check** | Refuses to start a sync that would fill the disk (keeps 5 GB headroom). |
| 🤖 **Scriptable** | `r5sync` CLI with `--json` and NDJSON progress, plus a localhost HTTP API. Agents and shell scripts can do everything the GUI can. |
| ☕ **No sleep mid-sync** | Keeps the Mac awake during a transfer. |
| 🔌 **Auto-sync** | Optionally starts syncing as soon as a camera or card with new files appears. |
| 🖼️ **Instant thumbnails** | Built from the full-size JPEG embedded in each RAW (≈ 0.1 s per photo, no RAW decode). You browse previews while every edit and export works from the original file. |
| 🧹 **Auto-curation (free, on-device)** | Hides blurry and unusable frames, groups bursts and similar shots into moments, and picks the best of each and the best of the shoot. Runs after every sync; nothing is deleted, and your own flags always win. |
| ✨ **AI editing** | Claude looks at a photo and sets develop sliders; R5 Sync renders a **new copy** from the RAW. Style presets, "match this photo's look", batch consistency, and editable recipes. |
| 💬 **Ask Claude** | Plain-English requests over your library: search, look, flag, edit, export, caption. |
| 📤 **Exports and sharing** | Smaller copies (1080 / 2048 / 3840 px / full, JPEG or HEIC) in a nested `Exports/<size>px/` folder or any folder you choose, using each photo's edited version when it has one. Plus *Add to Photos album*, *Copy to NAS album*, and AirDrop / Messages / Mail. |
| 🎬 **Scenes** | Each shoot is split into scenes (routines, sets, locations) from pauses and visual changes. Claude can name them ("Green dress solo", "Parasol group number") for ≈ $0.03 a shoot, and the grid gets jump-to headers. |
| 🧠 **Learns your taste** | Once you've picked and hidden at least 8 photos each, curation trains a small model on your choices and blends it into the scores. |
| 🎥 **Video** | Clips are imported, shown with poster frames, played inline, and can be trimmed losslessly into a new file. |
| 🔍 **Zoom** | Pinch, ⌘/⌥-scroll or +/− to zoom, 0 to fit, 1 for 100 %, double-click to toggle, drag to pan. The full-resolution image loads as you zoom in. |
| 🔌 **MCP server** | `r5sync mcp` exposes import, curation, editing and export as named tools for Claude Desktop, Claude Code and any other MCP client. |
| 🏷️ **Lightroom-friendly** | Writes XMP sidecars with stars, rejects, color labels, captions and keywords. |

## How it works

```mermaid
flowchart LR
    subgraph Sources
      CAM["Camera over USB-C<br/>(PTP via ImageCaptureCore)"]
      CARD["Card reader<br/>(mounted DCIM volume)"]
    end
    CAM --> PLAN
    CARD --> PLAN
    PLAN["Plan<br/>date filter · skip existing<br/>name collisions · free space"] --> STAGE[".r5sync-incoming/<br/>download + verify size"]
    STAGE -- atomic move --> LIB["~/Pictures/R5/YYYY-MM-DD/"]
    LIB -- mirror, verify, temp-name → rename --> NAS[("NAS share<br/>smb://diskstation.local/R5 Sync")]
    CLI["r5sync CLI"] -- HTTP --> API["Control API<br/>127.0.0.1:48751"]
    AGENT["AI agent / scripts"] -- HTTP --> API
    API --> PLAN
```

- **Camera:** uses Apple's `ImageCaptureCore` (the same layer as Image Capture), so there are no
  kernel extensions or `ptpcamerad`-killing tricks.
- **The GUI app is the hub.** macOS grants camera access to the *app*, not to terminals, so the
  CLI and API both talk to the running app (the CLI launches it in the background if needed).
- **A lock file** in the destination stops two syncs (app and CLI, or two Macs on the NAS) from
  writing to the same folder at once.

## Install

Requirements: **macOS 14 Sonoma or later** and the Swift toolchain. The Xcode **Command Line
Tools** are enough (`xcode-select --install`); you don't need full Xcode.

```sh
git clone https://github.com/redbotster/r5-sync.git
cd r5-sync
./build.sh --install
```

This builds a release binary, wraps it in `R5 Sync.app`, ad-hoc signs it, copies it to
`/Applications`, and links the `r5sync` command into `/usr/local/bin`.

**First launch:** macOS asks whether **R5 Sync** may access files on removable volumes. Click
**Allow**. macOS requires this even for a USB camera, and without it the camera is invisible (see
[Troubleshooting](#troubleshooting)). The app is signed with a stable identifier, which lets the
permission carry over when you rebuild.

## Using the app

1. Connect the camera (turn it on) or insert a card in a reader.
2. R5 Sync shows each source with its file count and **how many are new**.
3. Choose which photos to sync (*All*, *Last 48 hours*, …) and press **Sync**.

The Activity panel shows every retry and failure in plain language. It's saved to
`~/Library/Logs/R5Sync.log` and the last 500 lines are reloaded when the app starts, so the history
survives restarts. The file is trimmed automatically once it passes 5 MB.

**Getting around:**

| | |
|---|---|
| Sidebar | Import · All Photos · Best of Set · Picks · Edited · Videos · Hidden · each shoot day |
| ⌘1 – ⌘6 | Jump to Import, All Photos, Best, Picks, Edited, Hidden |
| ⌘K | Command palette: places, shoots, actions and photo search in one box |
| ⌘[ / ⌘] | Back / forward |
| ⌘J | Ask Claude panel |
| ⌘/ | Every keyboard shortcut |

## Command line

```text
r5sync status   [--json] [--timeout SEC]   Sources, file counts, how many are new
r5sync sync     [--json] [--since WHEN] [--until WHEN]
                                           Download what's missing; waits until done
r5sync nas      [--json]                   Mirror the library to the NAS now
r5sync progress [--json]                   Progress of a running sync
r5sync cancel                              Stop after the current file
r5sync log      [--json] [-n N]            Recent activity
r5sync config   [--json] [--dest PATH] [--by-date | --flat] [--auto-sync on|off]
                [--range all|last24h|last48h|last7d]
                [--nas-url smb://host/Share | /Volumes/Share/folder | ""] [--nas on|off]
r5sync diagnose [--json]                   Raw USB bus vs. what the app can see
```

`WHEN` can be `90m`, `48h`, `7d`, `2w`, `2026-12-10` or a full ISO-8601 timestamp.

```sh
$ r5sync status
Destination: ~/Pictures/R5 (date folders)
• EOS_DIGITAL [card] — 3618 files (181.29 GB), 381 new (21.19 GB)
NAS: diskstation / R5 Sync — connected, 8.8 TB free · copies after each sync

$ r5sync sync --since 48h          # example output
Downloading [1/381] 4P0A5914.CR3 — 0 KB/21.19 GB
…
Copied 381, failed 0 in 1452s
NAS: copied 381, failed 0
```

With `--json`, `sync` and `nas` stream one JSON object per line, and the last line is always the
result:

```json
{"type":"progress","phase":"Downloading","index":42,"total":381,"current_file":"4P0A5955.CR3","bytes_done":2316000000,"bytes_total":21190000000,"bytes_per_second":15100000,"eta_seconds":1250,"failed":0}
{"type":"result","ok":true,"copied":381,"failed":0,"failed_files":[],"nas":{"ok":true,"copied":381,"failed":0}}
```

**Exit codes:** `0` ok · `1` some files failed · `2` no camera/card, or another error · `3` a sync is
already running · `64` bad usage.

### Library commands

```sh
r5sync library                         # counts: photos, best, picks, hidden, edited
r5sync curate [--ai]                   # re-run curation (on-device; --ai adds Claude's review)
r5sync photos --filter best            # list best-of-set (also: picks, hidden, edited)
r5sync search "spin blue dress"        # captions, keywords, scene tags, notes
r5sync flag pick 2026-12-12/4P0A6014.CR3
r5sync export --filter picks --size 2048          # → DAY/Exports/2048px/
r5sync edit --preset "Warm film" --filter picks   # AI edit into DAY/Edits/ (asks before spending)
r5sync edit --prompt "brighter, natural skin" --like 2026-12-12/4P0A6100.CR3 2026-12-12/4P0A6014.CR3
r5sync describe --folder 2026-12-12    # AI captions + keywords
r5sync xmp                             # sidecars for Lightroom / Capture One
r5sync ask "hide every frame where her eyes are closed, then export my picks at 1080 px"
r5sync ai --key -                      # store the Claude API key (reads stdin)
r5sync presets --add "Rink" --prompt "neutral white ice, natural skin, lift shadows"
```

## HTTP API (for scripts and AI agents)

When the app is running it listens on **`http://127.0.0.1:48751`** (localhost only). All responses
are JSON.

| Method | Path | What it does |
|---|---|---|
| `GET` | `/status` | Sources, counts, `new_files`/`new_bytes`, settings, NAS state, `diagnosis`, `settled` |
| `GET` | `/progress` | Phase, file index, bytes, speed, ETA, `last_result` |
| `GET` | `/log?n=100` | Recent activity lines |
| `POST` | `/sync` | Start a sync. Optional body `{"since":"48h","until":"2026-12-12"}` |
| `POST` | `/nas` | Mirror to the NAS now |
| `POST` | `/cancel` | Stop after the current file |
| `POST` | `/rescan` | Re-check sources |
| `POST` | `/config` | `{"destination", "organize_by_date", "auto_sync", "range_preset", "nas_url", "nas_subpath", "nas_enabled"}` |

```sh
curl -s localhost:48751/status | jq '.new_files'
curl -s -X POST localhost:48751/sync -d '{"since":"24h"}'
```

`CLAUDE.md` in this repo is a short briefing for coding agents (such as Claude Code) on how to
drive and modify the app. An MCP server would be a thin wrapper over this same API.

Library and AI endpoints (all JSON):

| Endpoint | |
|---|---|
| `GET /library`, `GET /library/photos?folder=&filter=&limit=`, `GET /library/search?q=` | Summary, photo records, search |
| `POST /library/thumbnails`, `/library/curate {"ai":bool}`, `/library/cancel` | Jobs (one at a time; poll `GET /library` → `job`, `last_job`) |
| `POST /library/flag {"flag":"pick|hidden|clear","paths":[…]}` | Flags |
| `POST /library/export {"paths"|"folder"+"filter", "max_pixel", "format", "from_raw"}` | Exports |
| `POST /library/edit {targets, "instruction", "preset", "reference_path"}`, `/library/estimate` | AI edit, cost estimate |
| `POST /library/render {"path", "recipe":{"exposure":0.3,…}}` | Apply an explicit recipe (no AI, free) |
| `POST /library/describe`, `POST /library/xmp` | Captions, sidecars |
| `GET/POST /ai`, `POST /ai/presets`, `/ai/presets/delete` | Model, key, house style, prompts, presets |
| `POST /assistant {"prompt","reset"}`, `GET /assistant`, `POST /assistant/stop` | Ask Claude |
| `POST /ai/ui {"tab":"library","snapshot":"/path.png"}` | Switch tab; save a PNG of the window (lets an agent see the UI) |

## NAS backup

R5 Sync can keep a second copy of your library on a network share.

1. Create a shared folder on the NAS (e.g. Synology DSM → *Control Panel → Shared Folder* →
   `R5 Sync`) and give your user read/write access.
2. Connect to it once in Finder (**⌘K** → `smb://diskstation.local/R5 Sync`) and tick
   *Remember this password in my keychain*.
3. In R5 Sync, under **NAS backup**, click **Set up…**, pick the share, and tick **Copy to the NAS
   after every sync**. From the CLI: `r5sync config --nas-url "/Volumes/R5 Sync" --nas on`

How the mirror behaves:
- It keeps the same layout as your local library (`2026-12-12/IMG_0001.CR3`).
- A file counts as present on the NAS when the same relative path has the same size.
- Each file is copied to `.r5sync-partial-…`, its size is checked, then it's renamed, so a dropped
  Wi-Fi link never leaves a truncated photo.
- **It never deletes anything on the NAS.** Removing photos locally doesn't remove the backup.
- If the share isn't mounted, it mounts it with `NetFS` using your Keychain credentials. An existing
  AFP mount of the same share is recognised, and new mounts use SMB because AFP is deprecated.
- The mirror also runs after a *partial* sync, so whatever arrived is backed up.

## Library: curate, edit, export

Pick a collection or a shoot day in the sidebar. Inside a shoot, the grid is split into scenes (the
**Scenes** toolbar menu jumps between them), and the *All / Best / Picks / Edited / Hidden* switch
narrows it. Search covers file names, AI captions and keywords, on-device scene tags and curation notes.

| Key | Action |
|---|---|
| Arrow keys (⇧ to extend) | Move the selection in the grid |
| Return / Space / double-click | Open the viewer |
| ← → (in the viewer) | Previous / next photo |
| Esc / Space (in the viewer) | Back to the grid |
| + − 0 1 Z | Zoom in / out / fit / 100 % / toggle |
| P / X / U | Pick / hide / back to automatic |
| E | AI edit the current photo |
| ⌘-click, ⇧-click | Multi-select (toolbar actions apply to the selection, or to everything shown) |

**Curation, step by step** (all on your Mac and free; the thresholds are tuned for dim, high-ISO
indoor shoots):

1. Sharpness is measured on the *subject* (faces, else salient objects): the strongest edges in that
   region, so a shallow-depth-of-field portrait isn't called blurry.
2. Frames from the same burst or moment (≤ 2 s apart, or visually similar within 90 s) are grouped.
   A frame is hidden as **blurry** only if it's clearly softer than the sharpest frame of its moment.
3. **Unusable** means essentially black or more than half blown out. Dark stage shots are kept,
   because the RAW can recover them.
4. Scores combine Apple's aesthetic model, subject sharpness and face quality. The best frame of each
   moment becomes its pick, and the top frames overall become **best of set**.

Hidden photos are only hidden in the library and are never moved or deleted. **Picks and hides you
make yourself always win.**

**Your files:**

```
~/Pictures/R5/2026-12-12/
  4P0A6014.CR3                    original (never modified)
  Edits/4P0A6014-ai1.jpg          AI edit (full resolution, EXIF kept)
  Edits/4P0A6014-ai1.json         its recipe + instruction (re-editable)
  Exports/2048px/4P0A6014.jpg     export
~/Pictures/R5/.r5sync/            catalog, thumbnails, previews (safe to delete; rebuilt)
```

## AI features (Claude)

Add a Claude API key in **Settings (⌘,)**, where it's stored in your Keychain, or run
`r5sync ai --key -` and paste it. `ANTHROPIC_API_KEY` or `ant auth login` also work.
Every paid action shows an estimate first.

| Feature | What it does | Typical cost* |
|---|---|---|
| **AI edit** | Claude sees the photo (plus an optional reference photo) and returns a develop recipe: exposure, white balance, tone, color, clarity, noise reduction, vignette, straighten, crop, plus **subject / background** adjustments (brighten the skater, darken or desaturate or soften the crowd) using an on-device subject mask. It's rendered from the RAW with lens correction into a new copy. | ≈ $0.02 / photo |
| **Scene names** | Names each scene of a shoot from its best frame. | ≈ $0.03 / shoot |
| **Style presets** | *Natural pro, Bright & airy, Moody, Warm film, B&W, Stage light, Social 4:5*, plus your own. A preset can carry a reference photo ("match this look"). | — |
| **AI curation** | A second opinion on auto-hidden frames (it rescues intentional motion blur), ranking inside each burst by expression and timing, and choosing the best of the shoot. | ≈ $1–2.50 / 400 photos |
| **Captions & keywords** | A one-line caption and search keywords, also written to XMP. | ≈ $0.003 / photo |
| **Ask Claude** | An assistant with tools over your library (`find_photos`, `view_photos`, `set_flag`, `edit_photos`, `refine_edit`, `export_photos`, `curate`, `describe_photos`, presets, XMP). Large batches ask for confirmation. | depends |
| **Your style** | A note added to every request, e.g. *"youth figure skating; keep skin natural under colored stage light; never crop off skates"*. Prompts and the model (Opus 5.5 / Sonnet 5.5 / Haiku 5.5) are editable. | — |

<sub>*Claude Opus 5.5 list prices; Sonnet and Haiku are cheaper. Refusal fallbacks are enabled:
if a safety classifier declines a request, the API retries it on a fallback model automatically.</sub>

Every AI edit is non-destructive and **re-editable**. Open it in the viewer, move the sliders, and
render another copy, or tell the assistant *"make 4P0A6014-ai1 a bit warmer"* (`refine_edit`). Before
applying a recipe, the RAW render is calibrated to the camera's own colors, so edits start from what
Claude (and you) actually saw.

**Example: edit every pick and put them in one folder**

```sh
r5sync edit --filter picks --preset "Stage / concert light" --yes     # 66 photos ≈ $1.35
r5sync export --filter picks --size full --to ~/Pictures/Nutcracker  # uses the edited versions
```

## MCP server

`r5sync mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server over stdio.
It's a thin layer over the app's HTTP API, so any MCP client can import, browse, curate, edit and
export with named tools: `import_status`, `import_photos`, `import_progress`, `library_summary`,
`find_photos`, `view_photos` (returns images), `set_flag`, `curate`, `export_photos`, `ai_edit`,
`render_recipe` (free), `estimate_cost`, `describe_photos`, `list_presets`, `show_in_app`.

```sh
claude mcp add r5sync -- /usr/local/bin/r5sync mcp          # Claude Code
```

```json
// Claude Desktop: ~/Library/Application Support/Claude/claude_desktop_config.json
{ "mcpServers": { "r5sync": { "command": "/usr/local/bin/r5sync", "args": ["mcp"] } } }
```

You don't need it for agents that can run shell commands: the CLI and HTTP API do the same.

## Troubleshooting

### "Image Capture gives me 0-byte files" / "the camera doesn't show up"

These are the real causes found while building this tool, roughly in order of likelihood.

**1. macOS privacy permission (most common).** On current macOS, `ptpcamerad`, the system daemon that
talks to cameras, checks the *Removable Volumes* privacy permission (`kTCCServiceSystemPolicyRemovableVolumes`)
for the requesting app. If it's denied, the camera is simply never listed, even though it's on the
USB bus. Processes started from SSH or a terminal often can't show the prompt and get
auto-denied. Fix: *System Settings → Privacy & Security → Files & Folders → R5 Sync → Removable
Volumes* (on). `r5sync diagnose` spots this case.

You can confirm it in the system log:
```sh
/usr/bin/log show --last 10m --predicate 'process == "ptpcamerad"' | grep TCC
#   TCC Access | NO - kTCCServiceSystemPolicyRemovableVolumes
```
(In zsh, plain `log` is a shell builtin. Use `/usr/bin/log`.)

**2. One corrupt file freezes the camera.** If the card holds a damaged file, the camera can hang
while macOS reads its metadata during cataloging. It times out after about 30 s and after that
returns **0 bytes for every read until it's power-cycled**. Every transfer then "succeeds" with an
empty file, which is exactly the Image Capture symptom. You can spot it in the log as a 30-second
`readStream` followed by a flood of `(bytes read):0`:
```sh
/usr/bin/log show --last 10m --predicate 'process == "ptpcamerad" AND eventMessage CONTAINS "readStream"' | grep -m3 -B1 "bytes read):0$"
```
Fix: put the card in a **card reader** (R5 Sync reads it directly, and the bad file only fails
itself), or find the file in the camera's playback and delete it. R5 Sync's circuit breaker stops
after 3 dead transfers in a row and tells you to power-cycle.

**3. Slow transfers: check the link speed.** `r5sync diagnose` reports when the camera or reader is
on **USB 2.0 (480 Mb/s, about 15–35 MB/s in practice)**. The R5's USB-C port supports SuperSpeed USB, but many
USB-C cables (especially charging cables) and many hubs and docks only carry USB 2.0. A USB 3 cable
plugged straight into the Mac, or a CFexpress reader on a 10 Gb/s port, is several times faster.

**4. Something else has the camera.** Quit EOS Utility, Image Capture, Lightroom's importer, and
browser tabs using WebUSB. Turn off the camera's Wi-Fi/Bluetooth, because the camera may refuse USB
while a wireless connection is active.

### Other notes
- **Dual-slot recording:** if the R5 records to both cards, the camera lists every shot twice. Copies
  with the same name and size are deduplicated automatically.
- **Undated files** go into `Undated/` and are only included when no date filter is set.
- **Logs:** `~/Library/Logs/R5Sync.log` (app), `/usr/bin/log show --predicate 'process == "ptpcamerad"'` (macOS).

## Project layout

```
Package.swift                SwiftPM package (no Xcode project needed)
build.sh                     Build, wrap in .app, sign, install
Sources/R5Sync/
  CLI.swift                  Entry point: GUI, or the r5sync CLI (talks to the app over HTTP)
  App.swift                  SwiftUI app, Import page, Settings
  MCP.swift                  `r5sync mcp`: MCP server over stdio
  UI/Navigation.swift        Sidebar, navigator (back/forward), Go menu, ⌘K palette, shortcuts
  UI/LibraryView.swift       Grid with day/scene sections, toolbar, sharing, thumbnail cells
  UI/LibrarySheets.swift     Viewer, AI edit, export, assistant panel, AI settings, video
  UI/ZoomView.swift          Zoomable image (NSScrollView magnification) and zoom controls
  Library/Catalog.swift      Per-photo records (.r5sync/catalog.json), EXIF summary
  Library/Thumbnails.swift   Thumbnail/preview cache from embedded JPEGs
  Library/Curator.swift      Vision analysis, sharpness, grouping, verdicts
  Library/Develop.swift      Core Image RAW pipeline, recipes, camera-color calibration
  Library/LibraryEngine.swift Jobs: thumbnails, curate, AI curate, export, AI edit, captions, XMP
  Library/LibraryAssistant.swift "Ask Claude" tool-use loop
  Library/ClaudeClient.swift Messages API (structured outputs, retries, Keychain auth)
  Library/AISettings.swift   Model, presets, editable prompts, house style
  SyncEngine.swift           Discovery, planning, verified copy, retries, date filter, NAS mirror
  Sources.swift              CameraSource (ImageCaptureCore) and CardSource (file system)
  NAS.swift                  Share detection, NetFS mounting, picked-folder → share URL
  ControlServer.swift        Localhost HTTP API (Network.framework)
  USBProbe.swift             IOKit check of the raw USB bus, for diagnosis
CLAUDE.md                    Briefing for AI coding agents
```

## FAQ

**Does it delete photos from the card?** No. R5 Sync only reads from the camera and card. Format
the card in the camera when you're ready.

**Will auto-sync create duplicates?** No. Anything already in the destination with the same name
and size is skipped, and the NAS mirror works the same way.

**Does it convert or rename RAW files?** No. Files are copied byte for byte with their original
names. Only a counter collision gets a ` (2)` suffix.

**Lightroom / Capture One?** Point their import at `~/Pictures/R5` (or the NAS folder), or use the
date folders as a watched folder.

**Why not gphoto2?** gphoto2 has to kill `ptpcamerad` to claim the camera, which fights macOS. Using
ImageCaptureCore keeps the system camera stack happy, and the card-reader path covers the cases
where the camera itself misbehaves.

## Disclaimer

Not affiliated with or endorsed by Canon Inc. "Canon" and "EOS" are trademarks of Canon Inc.
Use at your own risk, and keep your cards until your backups are verified.

## License

[MIT](LICENSE)
