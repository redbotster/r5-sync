# R5 Sync

**A small, reliable photo importer for the Canon EOS R5 on macOS: camera over USB-C, card reader, or straight to your NAS.**

Image Capture and EOS Utility can fail silently: a transfer starts, stalls, and leaves a folder of
**0-byte `.CR3` files**. R5 Sync is a native SwiftUI app that does one job: get every photo off
the camera or card, verified and in date folders, and optionally mirrored to a NAS. You can run it
by clicking a button, from the command line, or from an AI agent through a local JSON API.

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

The activity log at the bottom shows every retry and failure in plain language. The same lines are
written to `~/Library/Logs/R5Sync.log`.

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
  App.swift                  SwiftUI window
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
