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
- [More backups: cloud folders, Google Photos, Backblaze B2](#more-backups-cloud-folders-google-photos-backblaze-b2)
- [Safe to format and checksums](#safe-to-format-and-checksums)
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
| 🪄 **Enhance (restore)** | A final pass that cleans up high-ISO noise, sharpens gently and optionally repairs small faces. Runs **free on your Mac** (Core ML) or in the **cloud** (Replicate, ≈ $0.01/photo). Claude plans each photo, skips unrecoverable ones, and checks the result before it's kept. |
| 💬 **Ask Claude** | Plain-English requests over your library: search, look, flag, edit, export, caption. |
| 📤 **Exports and sharing** | Smaller copies (1080 / 2048 / 3840 px / full, JPEG or HEIC) in a nested `Exports/<size>px/` folder or any folder you choose, using each photo's edited version when it has one. Plus *Add to Photos album*, *Copy to NAS album*, and AirDrop / Messages / Mail. |
| 📚 **Shoots** | Consecutive days are grouped into one shoot in the sidebar (a weekend competition, a trip). Claude names them ("Nutcracker dress rehearsal") for about a cent each, or rename them yourself. |
| 🎬 **Scenes** | Each shoot is split into scenes (routines, sets, locations) from pauses and visual changes. Claude can name them ("Green dress solo", "Parasol group number") for ≈ $0.03 a shoot, and the grid gets jump-to headers. |
| 🧠 **Learns your taste** | **Review** steps through the photos you haven't decided on: P pick, X hide, 1–5 stars, and it moves on by itself. Once you've picked and hidden 8 photos each, curation trains a small model on your choices and blends it into the scores. |
| 🎨 **Try 3 looks** | Claude proposes three different grades of one photo in one request. Keep one as a full-size edit and save it as a preset that applies to other photos for free. |
| 🎞️ **Edit a whole scene** | Claude edits the best frame of a scene and the same look goes onto every other photo in it, free, so a routine looks consistent. |
| 🧪 **Sample first** | Bulk AI edits can do 3 spread-out samples first. Check them, then approve the rest (at batch price with Economy). |
| 🌐 **Web galleries** | Turn picks into a self-contained gallery folder (index.html, grid, full-screen viewer, downloads) in the library, on the NAS or in iCloud Drive. |
| 🔎 **Search everywhere** | When a search also matches photos in the other library (older shoots on the NAS), a banner offers to switch there. `r5sync search --everywhere` does both at once. |
| ⬆️ **Update check** | Checks GitHub releases once a day and shows a banner when a new version is out. It never installs anything by itself. |
| 🎥 **Video** | Clips are imported, shown with poster frames, played inline, and can be trimmed losslessly into a new file. |
| 🔍 **Zoom** | Pinch, ⌘/⌥-scroll or +/− to zoom, 0 to fit, 1 for 100 %, double-click to toggle, drag to pan. The full-resolution image loads as you zoom in. |
| 🔌 **MCP server** | `r5sync mcp` exposes import, curation, editing and export as named tools for Claude Desktop, Claude Code and any other MCP client. |
| 🛡️ **Safe to format** | Each card shows whether every file on it has a copy on your Mac and/or the NAS. **Check copies** then reads every copy back and compares SHA-256 with the card; only after a clean check can you **format the card** from the app (a manifest of what was on it is saved first). |
| 🚧 **Problem files** | Files that are empty on the card (the camera never finished writing them) or that failed to copy are listed on the card, with the reason and a **Retry failed** button. Empty files are skipped instead of stalling the import. |
| ⚡ **Overlapped import** | Each photo is copied on to the NAS and gets its thumbnail while the next one downloads, so the library and the backup are ready when the import finishes. |
| 🔐 **Checksums** | A SHA-256 fingerprint is taken of every file at import. `r5sync verify` re-reads the library (and the NAS copies) to catch silent corruption; backups can be verified as they're copied. |
| ☁️ **More backups** | Copy the library into Google Drive for desktop, iCloud Drive, Dropbox, an external disk… after each sync. "Edits & exports only" keeps RAW files out of paid cloud storage. |
| 📸 **Google Photos** | Upload picks or edits straight into a Google Photos album (your own OAuth client; RAWs go up as full-size JPEGs). |
| 👯 **Compare and bursts** | Compare 2–4 frames side by side with linked zoom. "Stack bursts" collapses each moment to its best frame (370 photos → 89 frames on a figure-skating show). |
| 🧑 **Find a person** | "Photos of This Person" ranks every photo by face similarity, all on your Mac. Name the person to search for them later. |
| ⭐ **Ratings and undo** | 1–5 stars (0–5 keys), pick/hide, and ⌘Z / ⇧⌘Z for every flag and rating change. Stars go into the XMP sidecars. |
| 🎚️ **Before / after, copy / paste** | Hold `\` for the original, `Y` for side by side. Copy an edit's settings (⇧⌘C) and paste them onto a whole scene (⇧⌘V) for free. Local edits include skin smoothing, background-only noise reduction and auto-level. |
| 💸 **AI cost controls** | Economy mode sends edits through the Message Batches API at half price. Prompts are cached, captions and scene names use Haiku, and Settings shows spending per month and feature with an optional monthly limit. |
| 🔔 **Menu bar and notifications** | A menu-bar icon shows what's on the card and imports or backs up in one click; notifications tell you when long jobs finish. Closing the window keeps R5 Sync running. |
| 🗄️ **Browse the NAS** | Switch the library to the NAS to browse every backed-up shoot, including ones no longer on your Mac. Its thumbnails are cached on the Mac. |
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
r5sync edit --preset "Stage / concert light" --filter picks --economy --yes   # Batch API, half price
r5sync rate 5 2026-12-12/4P0A6014.CR3            # stars 0–5
r5sync paste --from 2026-12-12/Edits/4P0A6014-ai1.jpg --folder 2026-12-12   # same look, no AI cost
r5sync person 2026-12-12/4P0A6270.CR3 --name Emma   # photos of the same person
r5sync gphotos --album "Nutcracker 2026" --filter picks
r5sync ai --small-model claude-haiku-5-5 --limit 20  # captions model, $20/month cap
r5sync shoots --name                   # Claude names unnamed shoots (≈ $0.01 each)
r5sync shoots --rename 2026-12-12 --to "Nutcracker dress rehearsal"
r5sync review                          # picks/hides so far and how many are unreviewed
r5sync looks 2026-12-12/4P0A6014.CR3 --hint "moodier"   # 3 looks; then --adopt 2 --save-as "Rink mood"
r5sync edit --preset "Natural pro" --scene 2026-12-12/4P0A6014.CR3   # best frame → whole scene
r5sync edit --preset "Warm film" --filter picks --sample   # 3 samples now …
r5sync approve                         # … then the rest (batch price if --economy was given)
r5sync gallery --filter picks --title "Nutcracker 2026" --to "/Volumes/R5 Sync/Galleries"
r5sync search "blue dress" --everywhere   # this library + the NAS library
```

### Backup and safety commands

```sh
r5sync safe                         # is every file on the card copied (Mac and/or NAS)?
r5sync check --card EOS_DIGITAL     # read every copy back and compare SHA-256 with the card
r5sync format --card EOS_DIGITAL --confirm EOS_DIGITAL   # only after a clean check
r5sync issues                       # empty-on-card and failed files, with reasons
r5sync retry                        # copy only what failed
r5sync update                       # is there a newer release?
r5sync verify [--nas]               # re-hash the library (and NAS copies) against import fingerprints
r5sync backup                       # NAS + every extra backup folder, now
r5sync config --backup-add "~/Library/CloudStorage/GoogleDrive-…/My Drive/R5" --jpegs
r5sync config --verify-checksums on --notifications on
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

## More backups: cloud folders, Google Photos, Backblaze B2

**Cloud folders.** Under *Import → More backups*, click **Add folder…**. R5 Sync suggests the Google
Drive for desktop, iCloud Drive, Dropbox and OneDrive folders it finds. After every sync (or with
**Back up now**) the library is copied there with the same rules as the NAS mirror: same layout,
skip what's present, verify, never delete. Choose **Edits & exports only** for cloud folders. A
shoot of RAWs is 20–40 GB, while its edits and exports are a few hundred MB.

**Google Photos.** Google requires each app to bring its own OAuth client, which takes about 5 minutes:
1. At [console.cloud.google.com](https://console.cloud.google.com), create a project and enable the
   **Photos Library API**.
2. Set up the *OAuth consent screen* (Google Auth Platform → Branding / Audience): External, add yourself as
   a test user. Then click **Publish app**. While an app is in *Testing*, Google expires its sign-in after
   7 days. A published but unverified personal app keeps working; you just click past "Google hasn't
   verified this app" once.
3. *Clients → Create client → Desktop app*.
4. In R5 Sync: **Settings (⌘,) → Sharing**, paste the client ID and secret, then **Sign in with Google**.

From a terminal or over SSH, step 4 is:

```sh
r5sync gphotos --setup --client-id ID.apps.googleusercontent.com --client-secret -   # paste the secret
r5sync gphotos --sign-in            # opens the consent page on the Mac and prints the link
# Approving on another device (phone)? Its last page, http://127.0.0.1:…, won't load. Copy that address:
r5sync gphotos --redirect 'http://127.0.0.1:PORT/?state=…&code=…'
r5sync gphotos --status
```

Then choose **Share → Upload to Google Photos album…** in the library, or run
`r5sync gphotos --album NAME --filter picks`. The app can only add photos and manage the albums it
created; it can't read the rest of your Google Photos. The sign-in token is kept in your Keychain. When an upload
finishes, the album's address is shown. Since March 2025 Google no longer lets apps share albums, so open the
album and tap **Share → Create link** yourself.

**Amazon Photos** gives Prime members unlimited full-resolution photo storage (RAW included). Install
Amazon Photos for Mac and add `~/Pictures/R5` as a backup folder in its settings.

**The cheapest offsite copy of everything: Backblaze B2 from the NAS.** On a Synology, install
**Hyper Backup**, create a task *Cloud service → S3 Storage → Backblaze B2*, select the `R5 Sync`
shared folder, and schedule it nightly. Turn on versioning and keep the default integrity check.
B2 costs about **$6 per TB per month**. A year of shooting (~2 TB) costs roughly $12/month, and your
Mac never has to stay awake for it.

| Option | Good for | Cost (2026, approx.) |
|---|---|---|
| NAS (local) | Fast second copy of everything | Hardware you own |
| Backblaze B2 via Hyper Backup | Offsite copy of all RAWs | ~$6/TB/month |
| Amazon Photos | Offsite RAWs if you have Prime | Included with Prime |
| Google Drive / iCloud folder | Edits & exports on every device | Your existing plan |
| Google Photos album | Sharing picks with family | Counts toward Google storage |

## Safe to format and checksums

- **Safe to format.** After every scan and sync, each card is compared with the library (and the NAS,
  if it's connected) by date folder, name and size. The Import page shows, for example, *"Safe to
  format: all 3,613 files are copied — 380 on Mac + NAS, 3,233 on the NAS only"*, or what's missing.
  `r5sync safe` prints the same thing. Files that are 0 bytes on the card itself are listed separately:
  there's nothing on the card to lose.
- **Check copies (byte-for-byte).** Name and size can't catch a copy that's the right size but
  corrupt. **Check copies** reads every Mac and NAS copy and compares its SHA-256 with the fingerprint
  taken while the file streamed off the card. For older imports without one, it re-reads the card.
  Expect roughly the time it takes to read everything once from the NAS.
- **Format card.** Enabled only after a clean check of the same card (less than 6 hours old, with the
  same file count). You type the card's name to confirm. It saves a manifest (every name, size, date,
  SHA-256 and where each copy lives) to `.r5sync/cards/`, then erases the card as exFAT with its name
  kept. It refuses anything that isn't removable external media. Canon still recommends formatting
  once more in the camera.
- **Fingerprints.** Every imported file gets a SHA-256 in `.r5sync/checksums.json`. `r5sync verify`
  re-reads every file and reports anything that changed. `--nas` also compares the NAS copies.
- **Verified backups.** With *Verify every backup copy with checksums* on, each NAS or backup copy is
  read back and compared before it's accepted.
- **Dual-card recording.** When both cards hold the same shot, it's counted and imported once, and the
  card row says how many second copies there were.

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

## Enhance (restoration)

A last sweep for photos you're keeping: open a photo and click **Enhance (restore)…** (or press `H`),
or pick it from the **AI Edit** toolbar menu or a right-click. It writes a new copy,
`Edits/<name>-enhanced<N>.jpg`, plus a JSON sidecar. The original is never touched.

1. **Plan (Claude, optional).** Claude looks at the photo and a 100% crop, then picks the noise-cleanup
   strength, decides whether faces need repair and suggests small tone fixes. If the photo has motion blur or
   missed focus, it skips it, because no tool can recover those without inventing detail.
2. **Restore.** Noise cleanup and sharpening (Real-ESRGAN, at three strengths), then optional face repair
   (GFPGAN) on faces that are small or soft. Large, sharp faces are left alone.
3. **Check (Claude, optional).** Claude compares before and after, as whole frames and 100% crops. It
   keeps the result, blends it 50/50 if it looks overdone, or rejects it.

| | On this Mac | Cloud (Replicate) |
|---|---|---|
| Cost | Free (plus ≈ $0.04 per photo for Claude's plan and check) | ≈ $0.01 per photo, plus Claude's plan and check |
| Privacy | Photos never leave the Mac | The photo is uploaded to Replicate |
| Speed (45 MP) | ≈ 2 min per photo, *Best*; ≈ 1 min, *Fast*. Measured on a 2019 Intel MacBook Pro; Apple Silicon is much faster. | ≈ 10–30 s per photo |
| Detail | Full resolution | Restored at 2048 px, then scaled back to full size |

By default it starts from the camera's own full-size JPEG, so colors match what you saw. Tick
*Start from the RAW* for more highlight room.

**Models.** About 80 MB, downloaded on first use from this repo's `models-v1` release and verified by
SHA-256, then stored in `~/Library/Application Support/R5Sync/Models`. Manage them in
**Settings → AI → Enhance**, or with `r5sync models --download | --remove`. `tools/convert_models.py`
rebuilds them from the original weights. Licenses: Real-ESRGAN is BSD-3-Clause. GFPGAN is Apache-2.0, but
parts of its face model come from NVIDIA StyleGAN2 and are **for non-commercial use only**. Face repair is
off by default.

**Cloud.** Add a Replicate API token in **Settings → AI → Enhance**, run `r5sync models --token -`, or
set `REPLICATE_API_TOKEN`. The default model is `nightmareai/real-esrgan`; change it with
`--cloud-model owner/name`.

```sh
r5sync enhance --filter picks --faces --yes          # every pick, on this Mac, Claude plans and checks
r5sync enhance --fast --no-ai 2026-12-12/4P0A6014.CR3 # quick, no Claude
r5sync enhance --cloud --strength medium PATH...     # in the cloud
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
- **Speed:** the R5's USB-C port and most cheap readers run at USB 2.0 (~16–35 MB/s), and so does
  anything plugged into a USB 2.0 hub or dock. A **CFexpress Type B reader on a USB 3.2 / 10 Gb/s
  port, plugged straight into the Mac**, reads 500+ MB/s, which turns an hour-long card into a few
  minutes. The Import page warns when a source is on a USB 2.0 link.
- **Keychain prompt after updating:** a self-built app gets a new signature each build, so macOS asks
  again for the Claude key. Click **Always Allow**. The prompt never freezes the app; AI features wait
  for it.
- **Logs:** `~/Library/Logs/R5Sync.log` (app), `/usr/bin/log show --predicate 'process == "ptpcamerad"'` (macOS).

## Project layout

```
Package.swift                SwiftPM package (no Xcode project needed)
build.sh                     Build, wrap in .app, sign, install
Sources/R5Sync/
  CLI.swift                  Entry point: GUI, or the r5sync CLI (talks to the app over HTTP)
  App.swift                  SwiftUI app, Import page, Settings
  MCP.swift                  `r5sync mcp`: MCP server over stdio
  Backup.swift               Checksums, extra backup folders, safe-to-format status
  Notifier.swift             macOS notifications
  GooglePhotos.swift         OAuth (loopback + PKCE) and Google Photos Library API uploads
  Library/Faces.swift        On-device face index and "photos of this person"
  UI/CompareView.swift       Side-by-side compare with linked zoom, stars, Open With
  UI/Navigation.swift        Sidebar, navigator (back/forward), Go menu, ⌘K palette, shortcuts
  UI/LibraryView.swift       Grid with day/scene sections, toolbar, sharing, thumbnail cells
  UI/LibrarySheets.swift     Viewer, AI edit, export, assistant panel, AI settings, video
  UI/ZoomView.swift          Zoomable image (NSScrollView magnification) and zoom controls
  Library/Catalog.swift      Per-photo records, EXIF summary
  Library/CatalogStore.swift SQLite storage (.r5sync/catalog.sqlite; one row per photo)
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
Tests/R5SyncTests/           Swift Testing suite (`swift test`): dates, recipes, pricing, checksums
CLAUDE.md                    Briefing for AI coding agents
```

### Building for other Macs

`./build.sh` ad-hoc signs the app, which is fine on your own Mac. To share it, sign with a Developer ID
and notarize:

```sh
xcrun notarytool store-credentials r5sync --apple-id you@example.com --team-id TEAMID   # once
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=r5sync ./build.sh
```

That builds with the hardened runtime, notarizes, staples, and leaves `build/R5 Sync.zip` ready to
hand out.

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
