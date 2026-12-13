import Foundation
import AppKit

@main
enum Entry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        // Launched from Finder/`open` (or with no subcommand): run the GUI.
        if args.isEmpty || args.first?.hasPrefix("-psn") == true || args.first?.hasPrefix("-NS") == true {
            R5SyncApp.main()
        } else {
            CLI(args: args).run()
        }
    }
}

/// Headless interface for scripts and AI agents. It drives the R5 Sync app through its
/// localhost control API (launching the app in the background if needed), because macOS
/// grants camera access to the app — not to terminals or SSH sessions.
struct CLI {
    let args: [String]

    static let usage = """
    r5sync — sync photos from a Canon camera (USB) or memory card to a folder.

    USAGE
      r5sync status   [--json] [--timeout SEC]   Sources, file counts, how many are new
      r5sync sync     [--json] [--timeout SEC] [--since WHEN] [--until WHEN]
                                                 Download everything not yet in the destination; waits until done.
                                                 WHEN = 48h, 7d, 90m, 2026-12-10, or ISO-8601. Default: the app's range setting.
                      [--to nas | PATH]          Copy straight to the NAS / a folder, not the local library
                                                 (all dates unless --since; resumes after a relaunch)
      r5sync nas      [--json]                   Copy the local library to the NAS now (skips what's already there)
      r5sync progress [--json]                   Progress of a running sync
      r5sync cancel                              Stop after the current file
      r5sync log      [--json] [-n N]            Recent activity
      r5sync backup   [--json]                   NAS + every extra backup folder now
      r5sync verify   [--nas] [--json]           Re-hash the library (and NAS copies) against import fingerprints
      r5sync safe     [--json]                   Is every file on the card copied (Mac and/or NAS)?
      r5sync check    [--card NAME] [--json]     Read every Mac/NAS copy back and compare SHA-256 with the card
      r5sync format   --card NAME --confirm NAME Erase a card (only after a clean `check`; saves a manifest first)
      r5sync issues   [--json]                   Files empty on the card, or that failed to copy (with reasons)
      r5sync retry                               Copy only the files that failed last time
      r5sync update   [--json]                   Check GitHub for a newer version
      r5sync config   [--json] [--dest PATH] [--by-date | --flat] [--auto-sync on|off]
                      [--range all|last24h|last48h|last7d]
                      [--nas-url smb://host/Share | /Volumes/Share/folder | ""] [--nas on|off]
                      [--backup-add PATH [--jpegs]] [--backup-remove PATH] (Google Drive, iCloud Drive, a disk…)
                      [--verify-checksums on|off] [--notifications on|off]
      r5sync diagnose [--json]                   USB bus vs. camera-service check

    LIBRARY (browse, curate, edit — originals are never modified)
      r5sync library  [--json]                   Counts: photos, thumbnails, best, picks, hidden, edited
      r5sync photos   [--folder DAY] [--filter all|best|picks|hidden|edited] [--limit N] [--json]
      r5sync search   QUERY [--folder DAY] [--filter F] [--everywhere] [--json]
                                                 Searches names, AI captions/keywords, scene tags, notes
                                                 (--everywhere also searches the NAS library's catalog)
      r5sync shoots   [--name | --name-all] [--rename DAY --to NAME] [--json]
                                                 Shoots (consecutive days); Claude can name them
      r5sync review   [--folder DAY] [--json]    Your picks/hides so far (taste learning) and what's unreviewed
      r5sync looks    PATH [--hint TEXT] | PATH --adopt N [--save-as NAME]
                                                 Claude proposes 3 looks; keep one (and save it as a free preset)
      r5sync approve  [--now] [--discard]        Run (or drop) the rest of a sampled bulk edit (`edit --sample`)
      r5sync gallery  [TARGETS] [--title T] [--to DIR]  Web gallery folder (index.html); default: picks
      r5sync thumbs   [--force]                  Build thumbnail + preview cache
      r5sync curate   [--folder DAY] [--ai] [--yes]
                                                 Hide blurry/unusable, group bursts, pick best of set
      r5sync flag     pick|hidden|clear PATH...  Set or clear a flag
      r5sync rate     0-5 PATH...                Your star rating (0 clears); written to XMP
      r5sync paste    --from EDIT [--geometry] TARGETS  Apply an edit's settings to other photos (free)
      r5sync gphotos  --setup --client-id ID --client-secret -   |  --sign-in [--no-open]  |  --redirect URL  |  --status
      r5sync gphotos  --album NAME TARGETS       Upload to a Google Photos album (edits when they exist)
      r5sync person   PATH [--name NAME]         Photos of the same person (face match on this Mac)
      r5sync export   [--size 2048|full] [--format jpeg|heic] [--raw] [--to DIR] [--originals]
                      [--folder DAY] [--filter F] [PATH...]
                                                 Copies into DAY/Exports/<size>px/ (or --to DIR); uses each
                                                 photo's newest edit unless --originals
      r5sync enhance  [--cloud] [--strength auto|light|medium|strong] [--fast] [--faces] [--no-ai|--no-plan|--no-check]
                      [--no-look] [--raw] [--folder DAY] [--filter F] [--yes] [PATH...]   restoration pass → Edits/
      r5sync models   [--download|--remove] [--token TOKEN|-] [--cloud-model owner/name]   Enhance models & cloud token
      r5sync edit     [--prompt "..."] [--preset NAME] [--like PATH] [--economy] [--folder DAY] [--filter F] [--yes] [PATH...]
                                                 AI develop from RAW into new copies in DAY/Edits/
                                                 --sample: edit 3 first, then `r5sync approve` the rest
                                                 --scene PATH: edit the scene's best frame, apply to the rest (free)
      r5sync describe [--folder DAY] [--filter F] [PATH...]   AI captions + keywords
      r5sync xmp      [--folder DAY]             Write XMP sidecars (stars, rejects, captions) for Lightroom
      r5sync ask      "PROMPT" [--new]           Tell Claude what to do with the library (tools: search, view,
                                                 flag, edit, export, curate…); prints the conversation
      r5sync ai       [--key -] [--model ID] [--small-model ID] [--limit USD] [--house-style "..."] [--json]
                                                 Show / set AI settings. --key - reads the API key from stdin.
      r5sync presets  [--add NAME --prompt "..." [--like PATH]] [--delete NAME]
      r5sync mcp                                 MCP server on stdio (Claude Desktop / Claude Code / any MCP client)
      r5sync help

    --json  Machine-readable output. `sync --json` prints one JSON object per line
            ({"type":"progress"|"result", ...}); the last line is always the result.

    The same API is available directly: curl http://127.0.0.1:\(ControlServer.port)/status
    (GET /status /progress /log  ·  POST /sync /cancel /rescan /config  ·  /library/*  ·  /ai  ·  /assistant)

    EXIT CODES  0 ok · 1 some files failed · 2 no source / error · 3 sync already running · 64 bad usage
    Log file: ~/Library/Logs/R5Sync.log
    """

    var json: Bool { args.contains("--json") }
    func value(_ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let cmd = args[0]
        let timeout = Double(value("--timeout") ?? "") ?? 120
        switch cmd {
        case "help", "--help", "-h":
            print(Self.usage); exit(0)

        case "status":
            ensureApp()
            var s = waitSettled(timeout: timeout)
            if s["settled"] as? Bool != true { s["warning"] = "Timed out waiting for sources to finish loading" }
            if json { emit(s) } else { printStatus(s) }
            exit(((s["sources"] as? [Any])?.isEmpty ?? true) ? 2 : 0)

        case "sync":
            ensureApp()
            let s = waitSettled(timeout: timeout)
            if (s["sources"] as? [Any])?.isEmpty ?? true {
                fail((s["diagnosis"] as? String) ?? "No camera or memory card found", code: 2)
            }
            let before = (get("/progress")?["run_id"] as? Int) ?? 0
            var body: [String: Any] = [:]
            if let v = value("--since") { body["since"] = v }
            if let v = value("--until") { body["until"] = v }
            if let v = value("--to") { body["to"] = v }
            let (code, resp) = request("POST", "/sync", body: body)
            if code == 400 { fail(resp?["error"] as? String ?? "bad request", code: 64) }
            if code == 409 { fail(resp?["error"] as? String ?? "A sync is already running", code: 3) }
            watchSync(afterRun: before)

        case "nas":
            ensureApp()
            let before = (get("/progress")?["run_id"] as? Int) ?? 0
            let (code, resp) = request("POST", "/nas")
            if code == 409 { fail(resp?["error"] as? String ?? "A sync is already running", code: 3) }
            if code != 202 { fail(resp?["error"] as? String ?? "Couldn't start NAS copy", code: 2) }
            watchSync(afterRun: before)

        case "backup":
            ensureApp()
            let before = (get("/progress")?["run_id"] as? Int) ?? 0
            let (code, resp) = request("POST", "/backup")
            if code == 409 { fail(resp?["error"] as? String ?? "A sync is already running", code: 3) }
            if code != 202 { fail(resp?["error"] as? String ?? "Couldn't start the backup", code: 2) }
            watchSync(afterRun: before)

        case "verify":
            ensureApp()
            let before = (get("/progress")?["run_id"] as? Int) ?? 0
            let (code, resp) = request("POST", "/verify", body: ["nas": args.contains("--nas")])
            if code != 202 { fail(resp?["error"] as? String ?? "Couldn't start verify", code: code == 409 ? 3 : 2) }
            // Wait for the run to finish, then print the verify summary (not the sync one).
            while ((get("/progress")?["run_id"] as? Int) ?? 0) <= before || (get("/progress")?["syncing"] as? Bool) == true {
                Thread.sleep(forTimeInterval: 2)
                if !json, let p = get("/progress"), let i = p["index"], let t = p["total"] { FileHandle.standardError.write(Data("\rVerifying \(i)/\(t)   ".utf8)) }
            }
            let v = get("/verify") ?? [:]
            if json { emit(v) } else { print("\n" + (v["summary"] as? String ?? "done")) }
            let bad = ((v["changed"] as? [Any])?.count ?? 0) + ((v["nas_different"] as? [Any])?.count ?? 0)
            exit(bad > 0 ? 1 : 0)

        case "update":
            ensureApp()
            let (_, r) = request("POST", "/update/check")
            if json { emit(r ?? [:]); exit(0) }
            if r?["update_available"] as? Bool == true { print("Version \(r?["latest"] ?? "") is available (you have \(r?["current"] ?? "")): \(r?["download"] as? String ?? r?["page"] as? String ?? "")") }
            else { print("Up to date (\(r?["current"] ?? "")).") }
            exit(0)

        case "issues":
            ensureApp()
            let r = get("/issues") ?? [:]
            if json { emit(r); exit(0) }
            let list = r["issues"] as? [[String: Any]] ?? []
            if list.isEmpty { print("No problem files.") }
            for i in list { print("\(i["kind"] ?? ""): \(i["name"] ?? "") — \(i["detail"] ?? "")") }
            exit(0)

        case "retry":
            ensureApp()
            let (code, resp) = request("POST", "/retry")
            if code != 202 { print(resp?["message"] as? String ?? resp?["error"] as? String ?? "Nothing to retry"); exit(code == 409 ? 3 : 0) }
            print("Retrying \(resp?["files"] ?? 0) file(s) — follow with `r5sync progress`.")
            exit(0)

        case "check":
            ensureApp()
            let card = value("--card")
            let before = (get("/progress")?["run_id"] as? Int) ?? 0
            let (code, resp) = request("POST", "/check", body: card.map { ["source": $0] } ?? [:])
            if code != 202 { fail(resp?["error"] as? String ?? "Couldn't start the check", code: code == 409 ? 3 : 2) }
            while ((get("/progress")?["run_id"] as? Int) ?? 0) <= before || (get("/progress")?["syncing"] as? Bool) == true {
                Thread.sleep(forTimeInterval: 3)
                if !json, let p = get("/progress"), let i = p["index"], let t = p["total"] {
                    FileHandle.standardError.write(Data("\rChecking \(i)/\(t) · ETA \((p["eta_seconds"] as? Int).map { "\($0 / 60)m" } ?? "…")   ".utf8))
                }
            }
            let v = get("/check" + (card.map { "?source=" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0) } ?? "")) ?? [:]
            if json { emit(v) } else {
                let c = v["check"] as? [String: Any]
                print("\n" + (c?["summary"] as? String ?? "done"))
                for k in ["mismatched", "missing", "unreadable"] { for n in (c?[k] as? [String] ?? []).prefix(20) { print("  \(k): \(n)") } }
                if let b = v["format_blocked"] as? String { print("Format: blocked — \(b)") } else { print("Format: allowed (`r5sync format --card NAME --confirm NAME`)") }
            }
            exit((v["check"] as? [String: Any])?["clean"] as? Bool == true ? 0 : 1)

        case "format":
            ensureApp()
            guard let card = value("--card"), let confirm = value("--confirm") else {
                fail("usage: r5sync format --card NAME --confirm NAME   (erases the card; requires a clean `r5sync check`)", code: 64)
            }
            let (code, resp) = request("POST", "/format", body: ["source": card, "confirm": confirm])
            if json { emit(resp ?? [:]) } else { print(resp?["message"] as? String ?? "failed") }
            exit(code == 200 && resp?["ok"] as? Bool == true ? 0 : 1)

        case "safe":
            ensureApp()
            _ = get("/safety?refresh=1"); Thread.sleep(forTimeInterval: 3)
            let r = get("/safety") ?? [:]
            if json { emit(r); exit(0) }
            for src in r["sources"] as? [[String: Any]] ?? [] {
                let s = src["safety"] as? [String: Any]
                print("\(src["name"] ?? ""): \(s?["summary"] ?? "not checked yet")")
                for m in s?["missing_examples"] as? [String] ?? [] { print("  not copied: \(m)") }
            }
            exit(0)

        case "progress":
            ensureApp(launch: false)
            let p = get("/progress") ?? [:]
            if json { emit(p) } else { printProgress(p) }
            exit(0)

        case "cancel":
            ensureApp(launch: false)
            let (_, r) = request("POST", "/cancel")
            if json { emit(r ?? [:]) } else { print((r?["cancelling"] as? Bool) == true ? "Cancelling after current file." : "No sync running.") }
            exit(0)

        case "log":
            ensureApp(launch: false)
            let n = value("-n") ?? "50"
            let r = get("/log?n=\(n)") ?? [:]
            if json { emit(r) } else {
                for l in (r["lines"] as? [[String: Any]]) ?? [] { print("\(l["time"] ?? "") [\(l["level"] ?? "")] \(l["message"] ?? "")") }
            }
            exit(0)

        case "config":
            var body: [String: Any] = [:]
            if let d = value("--dest") { body["destination"] = (d as NSString).expandingTildeInPath }
            if args.contains("--flat") { body["organize_by_date"] = false }
            if args.contains("--by-date") { body["organize_by_date"] = true }
            if let r = value("--range") { body["range_preset"] = r }
            if let u = value("--nas-url") { body["nas_url"] = u.hasPrefix("/") || u.hasPrefix("~") ? (u as NSString).expandingTildeInPath : u }
            if let n = value("--nas") {
                guard ["on", "off"].contains(n) else { fail("--nas takes on|off", code: 64) }
                body["nas_enabled"] = n == "on"
            }
            if let p = value("--backup-add") {
                var list = (get("/status")?["backups"] as? [[String: Any]]) ?? []
                list.removeAll { $0["path"] as? String == (p as NSString).expandingTildeInPath }
                list.append(["path": (p as NSString).expandingTildeInPath, "mode": args.contains("--jpegs") ? "jpegs" : "everything"])
                body["extra_backups"] = list
            }
            if let p = value("--backup-remove") {
                let list = ((get("/status")?["backups"] as? [[String: Any]]) ?? []).filter { $0["path"] as? String != (p as NSString).expandingTildeInPath }
                body["extra_backups"] = list
            }
            if let v = value("--verify-checksums") {
                guard ["on", "off"].contains(v) else { fail("--verify-checksums takes on|off", code: 64) }
                body["verify_checksums"] = v == "on"
            }
            if let v = value("--notifications") {
                guard ["on", "off"].contains(v) else { fail("--notifications takes on|off", code: 64) }
                body["notifications"] = v == "on"
            }
            if let a = value("--auto-sync") {
                guard ["on", "off"].contains(a) else { fail("--auto-sync takes on|off", code: 64) }
                body["auto_sync"] = a == "on"
            }
            if ping() {
                let (code, r) = body.isEmpty ? (200, get("/status")) : request("POST", "/config", body: body)
                if code != 200 { fail(r?["error"] as? String ?? "config failed", code: 2) }
                let st: [String: Any] = r ?? [:]
                var cfg: [String: Any] = [:]
                for k in ["destination", "organize_by_date", "auto_sync", "range_preset", "nas", "backups", "verify_checksums", "notifications"] {
                    cfg[k] = st[k] ?? NSNull()
                }
                if json { emit(cfg) } else { cfg.sorted { $0.key < $1.key }.forEach { print("\($0.key): \($0.value)") } }
            } else {
                // App not running: edit the shared settings directly.
                let d = SyncEngine.defaults
                if let v = body["destination"] { d.set(v, forKey: "destination") }
                if let v = body["organize_by_date"] { d.set(v, forKey: "organizeByDate") }
                if let v = body["auto_sync"] { d.set(v, forKey: "autoSync") }
                let cfg: [String: Any] = [
                    "destination": d.string(forKey: "destination") ?? (NSHomeDirectory() + "/Pictures/R5"),
                    "organize_by_date": d.object(forKey: "organizeByDate") as? Bool ?? true,
                    "auto_sync": d.object(forKey: "autoSync") as? Bool ?? false]
                if json { emit(cfg) } else { cfg.sorted { $0.key < $1.key }.forEach { print("\($0.key): \($0.value)") } }
            }
            exit(0)

        case "diagnose":
            let usb = USBProbe.canonDevicesOnBus()
            var d: [String: Any] = [
                "usb_canon_devices": usb.map { ["name": $0.name, "product_id": String(format: "0x%04x", $0.productID), "usb2_only": $0.highSpeedOnly] },
                "app_running": ping(),
            ]
            if let s = get("/status") {
                d["camera_service_sources"] = (s["sources"] as? [[String: Any]])?.map { $0["name"] ?? "" } ?? []
                d["diagnosis"] = s["diagnosis"]
            }
            if json { emit(d) } else {
                print("Canon devices on USB bus: " + (usb.isEmpty ? "none" : usb.map { "\($0.name)\($0.highSpeedOnly ? " (USB 2.0 speed — use a USB 3 cable/port for ~5-10x faster transfers)" : "")" }.joined(separator: ", ")))
                print("R5 Sync app running: \(d["app_running"]!)")
                if let srcs = d["camera_service_sources"] as? [Any] { print("Sources visible to app: \(srcs.isEmpty ? "none" : srcs.map { "\($0)" }.joined(separator: ", "))") }
                if let diag = d["diagnosis"] as? String { print("\n⚠️  \(diag)") }
            }
            exit(0)

        case "mcp":
            MCPServer(cli: self).run()

        case "library", "photos", "search", "rate", "shoots", "review", "looks", "approve", "gallery", "paste", "gphotos", "person", "thumbs", "curate", "flag", "export", "edit", "enhance", "models", "describe", "xmp", "ask", "ai", "presets":
            ensureApp()
            libraryCommand(cmd)

        default:
            fail("Unknown command '\(cmd)'.\n\n" + Self.usage, code: 64)
        }
    }

    // MARK: library

    /// Positional args after the command, skipping flags and their values.
    private var positional: [String] {
        let valued: Set<String> = ["--folder", "--filter", "--limit", "--size", "--format", "--prompt", "--preset", "--like",
                                   "--key", "--model", "--house-style", "--small-model", "--limit", "--from", "--album", "--name", "--card", "--confirm", "--rename", "--to", "--hint", "--adopt", "--save-as", "--title", "--backup-add", "--backup-remove", "--verify-checksums", "--notifications", "--add", "--delete", "--timeout", "-n", "--to", "--since", "--until", "--range", "--dest", "--nas-url", "--nas-subpath", "--nas", "--auto-sync", "--strength", "--token", "--cloud-model", "--client-id", "--client-secret", "--redirect"]
        var out: [String] = []; var i = 1
        while i < args.count {
            if valued.contains(args[i]) { i += 2; continue }
            if !args[i].hasPrefix("--") { out.append(args[i]) }
            i += 1
        }
        return out
    }

    private func targetBody(paths: [String]) -> [String: Any] {
        var b: [String: Any] = [:]
        if !paths.isEmpty { b["paths"] = paths }
        if let f = value("--folder") { b["folder"] = f }
        if let f = value("--filter") { b["filter"] = f }
        return b
    }

    private func post(_ path: String, _ body: [String: Any]) -> [String: Any] {
        let (code, obj) = request("POST", path, body: body)
        if code == 0 { fail("R5 Sync is not responding.", code: 2) }
        if code >= 400 { fail((obj?["error"] as? String) ?? "HTTP \(code)", code: code == 409 ? 3 : 2) }
        return obj ?? [:]
    }

    private func confirmCost(_ usd: Double, _ what: String) {
        guard usd > 0.5, !args.contains("--yes") else { return }
        if json || isatty(0) == 0 { fail(String(format: "%@ would cost about $%.2f. Re-run with --yes to proceed.", what, usd), code: 64) }
        print(String(format: "%@ will cost about $%.2f. Continue? [y/N] ", what, usd), terminator: "")
        if readLine()?.lowercased().hasPrefix("y") != true { exit(0) }
    }

    /// Polls until the library job finishes; prints progress, then the final job summary.
    private func waitLibraryJob() -> Never {
        var last = ""
        Thread.sleep(forTimeInterval: 0.5)
        while true {
            guard let l = get("/library") else { fail("R5 Sync stopped responding.", code: 2) }
            if let j = l["job"] as? [String: Any] {
                let line = "\(j["title"] ?? "") \(j["index"] ?? 0)/\(j["total"] ?? 0)"
                if line != last {
                    if json { emit(["type": "progress"].merging(j) { a, _ in a }) } else { print("\r\(line)", terminator: ""); fflush(stdout) }
                    last = line
                }
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            let lj = l["last_job"] as? [String: Any] ?? [:]
            if json { emit(["type": "result", "job": lj, "library": l.filter { ["photos", "best", "picks", "hidden", "edited"].contains($0.key) }]) }
            else {
                print("")
                if let m = l["message"] as? String { print(m) }
                print("Done: \(lj["index"] ?? 0)/\(lj["total"] ?? 0)" + ((lj["failed"] as? Int ?? 0) > 0 ? ", \(lj["failed"]!) failed" : "")
                      + ((lj["cost_usd"] as? Double ?? 0) > 0 ? String(format: " · $%.2f", lj["cost_usd"] as! Double) : ""))
                print("Library: \(l["photos"] ?? 0) photos · best \(l["best"] ?? 0) · picks \(l["picks"] ?? 0) · hidden \(l["hidden"] ?? 0) · edited \(l["edited"] ?? 0)")
            }
            exit((lj["failed"] as? Int ?? 0) > 0 ? 1 : 0)
        }
    }

    private func printPhotos(_ obj: [String: Any]) {
        if json { emit(obj); return }
        let photos = obj["photos"] as? [[String: Any]] ?? []
        for p in photos {
            var cols = [p["path"] as? String ?? ""]
            if let v = p["auto"] as? String { cols.append(v) }
            if let f = p["flag"] as? String, f != "none" { cols.append("flag:\(f)") }
            if let s = p["score"] as? Double { cols.append("score \(Int(s))") }
            if let n = (p["ai"] as? [String: Any])?["note"] as? String, !n.isEmpty { cols.append("“\(n)”") }
            if let c = p["caption"] as? String { cols.append(c) }
            print(cols.joined(separator: "  "))
        }
        print("\(obj["count"] ?? photos.count) photo(s)")
    }

    private func libraryCommand(_ cmd: String) -> Never {
        let paths = positional
        switch cmd {
        case "library":
            guard let l = get("/library") else { fail("R5 Sync is not responding.", code: 2) }
            if json { emit(l); exit(0) }
            print("Library: \(l["root"] ?? "")")
            print("\(l["photos"] ?? 0) photos · \(l["thumbnails"] ?? 0) thumbnails · \(l["analyzed"] ?? 0) analyzed")
            print("best \(l["best"] ?? 0) · picks \(l["picks"] ?? 0) · hidden \(l["hidden"] ?? 0) · edited \(l["edited"] ?? 0)")
            for f in l["folders"] as? [[String: Any]] ?? [] { print("  \(f["name"] ?? "")  \(f["photos"] ?? 0)") }
            print("Claude: \(l["ai_configured"] as? Bool == true ? "configured" : "not configured (r5sync ai --key -)")")
            exit(0)

        case "photos", "search":
            var q: [String] = []
            if cmd == "search" { q.append("q=" + (paths.joined(separator: " ").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")) }
            if let f = value("--folder") { q.append("folder=\(f)") }
            if let f = value("--filter") { q.append("filter=\(f)") }
            if let n = value("--limit") { q.append("limit=\(n)") }
            if args.contains("--everywhere") { q.append("everywhere=1") }
            guard let obj = get("/library/\(cmd == "search" ? "search" : "photos")?" + q.joined(separator: "&")) else { fail("No response", code: 2) }
            printPhotos(obj); exit(0)

        case "shoots":
            if args.contains("--name") || args.contains("--name-all") {
                _ = post("/library/shoots/name", ["all": args.contains("--name-all")]); waitLibraryJob()
            }
            if let id = value("--rename") { _ = post("/library/shoots/rename", ["id": id, "name": value("--to") ?? ""]); exit(0) }
            let list = get("/library/shoots")?["shoots"] as? [[String: Any]] ?? []
            if json { emit(["shoots": list]); exit(0) }
            for sh in list { print("\(sh["title"] ?? "")  ·  \(sh["count"] ?? 0) photos  ·  \((sh["folders"] as? [String] ?? []).joined(separator: ", "))") }
            exit(0)

        case "review":
            let r = get("/library/review" + (value("--folder").map { "?folder=" + $0 } ?? "")) ?? [:]
            if json { emit(r); exit(0) }
            print("Your picks: \(r["picks"] ?? 0), hides: \(r["hides"] ?? 0) (taste learning needs \(r["needed_each"] ?? 8) of each — \((r["taste_active"] as? Bool) == true ? "active" : "not yet"))")
            print("\(r["unreviewed"] ?? 0) photo(s) not reviewed yet. In the app: Library › Review (P pick, X hide, 1–5 stars; it moves on by itself).")
            exit(0)

        case "looks":
            guard let rel = paths.first else { fail("usage: r5sync looks PATH [--hint TEXT] | r5sync looks --adopt N [--save-as NAME]", code: 64) }
            if let n = value("--adopt").flatMap(Int.init) {
                var b: [String: Any] = ["index": n - 1]; if let nm = value("--save-as") { b["preset_name"] = nm }
                let r = post("/library/variants/adopt", b)
                if json { emit(r) } else { print("Saved edit: \(r["edit"] ?? "-")" + ((r["preset"] as? String).map { " · preset “\($0)”" } ?? "")) }
                exit(0)
            }
            confirmCost(0.08, "3 looks")
            let r = post("/library/variants", ["path": rel, "hint": value("--hint") ?? ""])
            if json { emit(r); exit(0) }
            for l in r["looks"] as? [[String: Any]] ?? [] {
                print("\(((l["index"] as? Int) ?? 0) + 1). \(l["name"] ?? "") — \(l["summary"] ?? "")\n   \(l["preview"] ?? "")")
            }
            print("Keep one: r5sync looks \(rel) --adopt N [--save-as \"My look\"]")
            exit(0)

        case "approve":
            if args.contains("--discard") { _ = post("/library/edit/approve", ["discard": true]); print("Discarded."); exit(0) }
            let p = get("/library/edit/pending")?["pending"] as? [String: Any]
            guard let p else { print("Nothing waiting for approval."); exit(0) }
            let usd = p["estimate_usd"] as? Double ?? 0
            confirmCost(usd, "the remaining \(p["remaining"] ?? 0) AI edits")
            _ = post("/library/edit/approve", ["economy": !args.contains("--now")]); waitLibraryJob()

        case "gallery":
            var b = targetBody(paths: paths)
            if b.isEmpty { b["filter"] = "picks" }
            b["title"] = value("--title") ?? "Gallery"
            if let d = value("--to") { b["destination"] = d }
            _ = post("/library/gallery", b); waitLibraryJob()

        case "thumbs":
            _ = post("/library/thumbnails", ["force": args.contains("--force")]); waitLibraryJob()

        case "curate":
            let ai = args.contains("--ai")
            if ai {
                var b: [String: Any] = ["action": "ai-curate"]; if let f = value("--folder") { b["folder"] = f }
                confirmCost(post("/library/estimate", b)["usd"] as? Double ?? 0, "AI curation")
            }
            var b: [String: Any] = ["ai": ai]; if let f = value("--folder") { b["folder"] = f }
            _ = post("/library/curate", b); waitLibraryJob()

        case "flag":
            guard let f = paths.first, ["pick", "hidden", "clear"].contains(f), paths.count > 1 else {
                fail("usage: r5sync flag pick|hidden|clear PATH...", code: 64)
            }
            let r = post("/library/flag", ["flag": f, "paths": Array(paths.dropFirst())])
            if json { emit(r) } else { print("Updated \(r["updated"] ?? 0) photo(s)") }
            exit(0)

        case "person":
            guard let p = paths.first else { fail("usage: r5sync person PATH [--name NAME]", code: 64) }
            var b: [String: Any] = ["path": p]
            if let n = value("--name") { b["name"] = n }
            let r = post("/library/person", b)
            if let e = r["error"] { fail("\(e)", code: 1) }
            Thread.sleep(forTimeInterval: 0.5)
            while (get("/library")?["job"] as? [String: Any]) != nil { Thread.sleep(forTimeInterval: 1) }
            Thread.sleep(forTimeInterval: 0.5)
            let m = get("/library/person") ?? [:]
            if json { emit(m) } else {
                print("\(m["count"] ?? 0) photo(s) of \(m["name"] ?? "this person"), closest first:")
                for x in (m["paths"] as? [String] ?? []).prefix(50) { print("  \(x)") }
            }
            exit(0)

        case "gphotos":
            if args.contains("--setup") || args.contains("--sign-in") || args.contains("--status") || value("--redirect") != nil || args.contains("--sign-out") {
                var b: [String: Any] = [:]
                if let id = value("--client-id") { b["client_id"] = id }
                if let s = value("--client-secret") { b["client_secret"] = s == "-" ? (readLine() ?? "") : s }
                if args.contains("--sign-out") { b["sign_out"] = true }
                if !b.isEmpty { _ = post("/google", b) }
                if let r = value("--redirect") {
                    let o = post("/google", ["redirect_url": r]); print((o["signed_in"] as? Bool ?? false) ? "Signed in to Google Photos." : "\(o["status"] ?? "Not signed in")")
                    exit(0)
                }
                if args.contains("--sign-in") {
                    let o = post("/google", ["sign_in": true, "open": !args.contains("--no-open")])
                    if json { emit(o); exit(0) }
                    print("Sign in here (this Mac's browser was opened unless --no-open):\n\(o["sign_in_url"] ?? "")\n")
                    print("On another device: after approving, copy the address of the page that fails to load (http://127.0.0.1:…)")
                    print("and run: r5sync gphotos --redirect 'THAT_ADDRESS'")
                    exit(0)
                }
                let s = get("/google") ?? [:]
                if json { emit(s) } else { print("Client: \((s["configured"] as? Bool ?? false) ? "set" : "not set") · Signed in: \((s["signed_in"] as? Bool ?? false) ? "yes" : "no") \(s["status"] ?? "")") }
                exit(0)
            }
            var b = targetBody(paths: paths)
            b["album"] = value("--album") ?? "R5 Sync"
            if b["paths"] == nil && b["folder"] == nil && b["filter"] == nil { fail("Say which photos: PATH..., --folder or --filter (e.g. --filter picks)", code: 64) }
            let r = post("/library/google-photos", b)
            if let e = r["error"] { fail("\(e)", code: 1) }
            if !json { print("Uploading \(r["photos"] ?? 0) photo(s) to “\(r["album"] ?? "")”…") }
            waitLibraryJob()

        case "paste":
            guard let from = value("--from") else { fail("usage: r5sync paste --from DAY/Edits/NAME.jpg [--geometry] (PATH... | --folder | --filter)", code: 64) }
            var b = targetBody(paths: paths)
            b["from"] = from
            if args.contains("--geometry") { b["geometry"] = true }
            let r = post("/library/apply-recipe", b)
            if r["error"] != nil { fail("\(r["error"]!)", code: 1) }
            if !json { print("Applying to \(r["photos"] ?? 0) photo(s)…") }
            waitLibraryJob()

        case "rate":
            guard let f = paths.first.flatMap(Int.init), (0...5).contains(f), paths.count > 1 else {
                fail("usage: r5sync rate 0-5 PATH...   (0 clears)", code: 64)
            }
            let r = post("/library/rate", ["rating": f, "paths": Array(paths.dropFirst())])
            if json { emit(r) } else { print("Updated \(r["updated"] ?? 0) photo(s)") }
            exit(0)

        case "export":
            var b = targetBody(paths: paths)
            if let s = value("--size") { b["max_pixel"] = s == "full" ? 0 : (Int(s) ?? 2048) }
            if let f = value("--format") { b["format"] = f }
            if args.contains("--raw") { b["from_raw"] = true }
            if let d = value("--to") { b["destination"] = (d as NSString).expandingTildeInPath }
            if args.contains("--originals") { b["use_edits"] = false }
            let r = post("/library/export", b)
            if !json { print("Exporting \(r["photos"] ?? 0) photo(s) to \(r["folder"] ?? "")") }
            waitLibraryJob()

        case "edit":
            var b = targetBody(paths: paths)
            if let p = value("--prompt") { b["instruction"] = p }
            if let p = value("--preset") { b["preset"] = p }
            if let l = value("--like") { b["reference_path"] = l }
            if args.contains("--economy") { b["economy"] = true }
            if args.contains("--sample") { b["sample"] = true }
            if args.contains("--scene") {
                guard let rel = paths.first else { fail("--scene needs one PATH (any photo in the scene)", code: 64) }
                var sb: [String: Any] = ["path": rel]; sb["instruction"] = b["instruction"]; sb["preset"] = b["preset"]
                confirmCost(0.05, "AI editing the scene's best frame")
                _ = post("/library/edit-scene", sb); waitLibraryJob()
            }
            if b["instruction"] == nil && b["preset"] == nil && b["reference_path"] == nil {
                fail("Give --prompt, --preset or --like.", code: 64)
            }
            if b["paths"] == nil && b["folder"] == nil && b["filter"] == nil { fail("Say which photos: PATH..., --folder or --filter.", code: 64) }
            confirmCost(post("/library/estimate", b)["usd"] as? Double ?? 0, "AI editing")
            _ = post("/library/edit", b); waitLibraryJob()

        case "enhance":
            // Final restoration pass (noise cleanup, sharpening, faces) → new copies in Edits/.
            var b = targetBody(paths: paths)
            if b["paths"] == nil && b["folder"] == nil && b["filter"] == nil { fail("Say which photos: PATH..., --folder or --filter.", code: 64) }
            b["provider"] = args.contains("--cloud") ? "cloud" : "mac"
            if let st = value("--strength") { b["strength"] = st }
            if args.contains("--fast") { b["quality"] = "fast" }
            if args.contains("--faces") { b["faces"] = true }
            if args.contains("--no-ai") { b["plan"] = false; b["check"] = false }
            if args.contains("--no-plan") { b["plan"] = false }
            if args.contains("--no-check") { b["check"] = false }
            if args.contains("--no-look") { b["look"] = false }
            if args.contains("--raw") { b["from_raw"] = true }
            var est = b; est["estimate_only"] = true
            let e = post("/library/enhance", est)
            if !json {
                let n = e["photos"] as? Int ?? 0, secs = e["seconds_each"] as? Int ?? 0
                print("Enhancing \(n) photo(s): about \(max(1, n * secs / 60)) min" + String(format: ", ≈ $%.2f", e["estimated_usd"] as? Double ?? 0))
            }
            confirmCost(e["estimated_usd"] as? Double ?? 0, "Enhancing")
            _ = post("/library/enhance", b); waitLibraryJob()

        case "models":
            if args.contains("--download") {
                let r = request("POST", "/library/enhance/models", body: ["faces": true]); emitOrPrint(r.1 ?? [:]) { "Installed: \(($0["installed"] as? [String] ?? []).joined(separator: ", "))" }
            } else if args.contains("--remove") {
                _ = post("/library/enhance/models", ["remove": true]); print("Removed.")
            } else {
                if let t = value("--token") {
                    let tok = t == "-" ? (readLine() ?? "") : t
                    _ = post("/config/enhance", ["replicate_token": tok]); print(tok.isEmpty ? "Token removed." : "Token saved.")
                }
                if let m = value("--cloud-model") { _ = post("/config/enhance", ["cloud_model": m]) }
                let m = get("/library/enhance/models") ?? [:]
                emitOrPrint(m) { m in
                    "Models: \((m["installed"] as? [String] ?? []).joined(separator: ", ").ifEmpty("none (downloaded on first use)"))\n"
                    + "Cloud: \((m["cloud_configured"] as? Bool ?? false) ? "configured" : "no token") · model \(m["cloud_model"] ?? "")"
                }
            }
            exit(0)

        case "describe":
            let b = targetBody(paths: paths)
            if b.isEmpty { fail("Say which photos: PATH..., --folder or --filter.", code: 64) }
            _ = post("/library/describe", b); waitLibraryJob()

        case "xmp":
            var b: [String: Any] = [:]; if let f = value("--folder") { b["folder"] = f }
            _ = post("/library/xmp", b); waitLibraryJob()

        case "ask":
            let prompt = paths.joined(separator: " ")
            let start = (post("/assistant", ["prompt": prompt, "reset": args.contains("--new")])["transcript_from"] as? Int) ?? 0
            var shown = start
            while true {
                Thread.sleep(forTimeInterval: 1)
                guard let a = get("/assistant") else { fail("R5 Sync stopped responding.", code: 2) }
                let t = a["transcript"] as? [[String: Any]] ?? []
                for e in t.dropFirst(shown) {
                    if json { emit(e) } else {
                        let k = e["kind"] as? String ?? "", text = e["text"] as? String ?? ""
                        switch k {
                        case "user": print("> \(text)")
                        case "tool": print("  · \(text)")
                        case "error": print("  ! \(text)")
                        default: print("\n\(text)\n")
                        }
                    }
                }
                shown = t.count
                if a["running"] as? Bool != true {
                    if !json { print(String(format: "(conversation cost so far ≈ $%.2f)", a["cost_usd"] as? Double ?? 0)) }
                    exit(t.last?["kind"] as? String == "error" ? 1 : 0)
                }
            }

        case "ai":
            var b: [String: Any] = [:]
            if let k = value("--key") {
                b["api_key"] = k == "-" ? (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespaces) : k
            }
            if let m = value("--model") { b["model"] = m }
            if let h = value("--house-style") { b["house_style"] = h }
            if let m = value("--small-model") { b["small_model"] = m }
            if let l = value("--limit").flatMap(Double.init) { b["monthly_limit_usd"] = l }
            let r = b.isEmpty ? (get("/ai") ?? [:]) : post("/ai", b)
            if json { emit(r); exit(0) }
            print("Claude: \(r["configured"] as? Bool == true ? "configured" : "not configured — r5sync ai --key - (reads key from stdin)")")
            print("Model: \(r["model"] ?? "")  ·  captions/scenes: \(r["small_model"] ?? "")")
            if let sp = r["spend"] as? [String: Any] {
                let lim = sp["monthly_limit_usd"] as? Double ?? 0
                print(String(format: "Spent this month: $%.2f%@", sp["this_month_usd"] as? Double ?? 0,
                             lim > 0 ? String(format: " (limit $%.2f)", lim) : " (no limit; set with --limit 20)"))
            }
            if let h = r["house_style"] as? String, !h.isEmpty { print("House style: \(h)") }
            print("Presets: " + ((r["presets"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: ", ") ?? ""))
            exit(0)

        case "presets":
            if let n = value("--add") {
                guard let p = value("--prompt") else { fail("--add needs --prompt", code: 64) }
                var b: [String: Any] = ["name": n, "instruction": p]; if let l = value("--like") { b["reference_path"] = l }
                _ = post("/ai/presets", b)
            } else if let n = value("--delete") {
                _ = post("/ai/presets/delete", ["name": n])
            }
            let r = get("/ai") ?? [:]
            let ps = r["presets"] as? [[String: Any]] ?? []
            if json { emit(["presets": ps]); exit(0) }
            for p in ps { print("\(p["name"] ?? "")\(p["built_in"] as? Bool == true ? "" : " (custom)")\n    \(p["instruction"] ?? "")") }
            exit(0)

        default:
            fail("Unknown command", code: 64)
        }
    }

    // MARK: sync watching

    private func watchSync(afterRun before: Int) -> Never {
        var lastIndex = -1
        var startedSeen = false
        while true {
            Thread.sleep(forTimeInterval: 1)
            guard let p = get("/progress") else { fail("Lost connection to R5 Sync app", code: 2) }
            let run = p["run_id"] as? Int ?? 0
            let syncing = p["syncing"] as? Bool ?? false
            if run > before { startedSeen = true }
            guard startedSeen else { continue }
            let idx = p["index"] as? Int ?? 0
            if idx != lastIndex && syncing {
                lastIndex = idx
                if json { var e = p; e["type"] = "progress"; e.removeValue(forKey: "last_result"); emit(e) } else { printProgress(p) }
            }
            if !syncing {
                var r = (p["last_result"] as? [String: Any]) ?? [:]
                if json { r["type"] = "result"; emit(r) } else {
                    if let e = r["error"] as? String { print("error: \(e)") }
                    print("Copied \(r["copied"] ?? 0), failed \(r["failed"] ?? 0) in \(r["seconds"] ?? 0)s")
                    if let n = r["nas"] as? [String: Any] {
                        print("NAS: copied \(n["copied"] ?? 0), failed \(n["failed"] ?? 0)" + ((n["error"] as? String).map { " — \($0)" } ?? ""))
                    }
                    if let f = r["failed_files"] as? [String], !f.isEmpty { print("Failed: " + f.joined(separator: ", ")) }
                }
                if r["error"] is String { exit(2) }
                if let n = r["nas"] as? [String: Any], n["error"] is String || (n["failed"] as? Int ?? 0) > 0 { exit(1) }
                exit((r["failed"] as? Int ?? 0) > 0 ? 1 : 0)
            }
        }
    }

    private func printProgress(_ p: [String: Any]) {
        guard p["syncing"] as? Bool == true else { print("No sync running."); return }
        let done = (p["bytes_done"] as? NSNumber)?.int64Value ?? 0
        let total = (p["bytes_total"] as? NSNumber)?.int64Value ?? 0
        let bps = (p["bytes_per_second"] as? NSNumber)?.int64Value ?? 0
        let eta = (p["eta_seconds"] as? Int).map { " · ETA \($0 / 60)m\($0 % 60)s" } ?? ""
        print("\(p["phase"] ?? "") [\(p["index"] ?? 0)/\(p["total"] ?? 0)] \(p["current_file"] ?? "") — \(fmtBytes(done))/\(fmtBytes(total)) · \(fmtBytes(bps))/s\(eta) · failed \(p["failed"] ?? 0)")
    }

    private func printStatus(_ s: [String: Any]) {
        print("Destination: \(s["destination"] ?? "")\((s["organize_by_date"] as? Bool) == true ? " (date folders)" : "")")
        let srcs = s["sources"] as? [[String: Any]] ?? []
        if srcs.isEmpty { print("No camera or memory card found.") }
        for src in srcs {
            let files = src["files"] as? Int
            let counts = files == nil ? "loading…" :
                "\(files!) files (\(fmtBytes((src["bytes"] as? NSNumber)?.int64Value ?? 0))), \(src["new_files"] ?? 0) new (\(fmtBytes((src["new_bytes"] as? NSNumber)?.int64Value ?? 0)))"
            print("• \(src["name"] ?? "") [\(src["kind"] ?? "")] — \(counts)")
        }
        if let n = s["nas"] as? [String: Any] {
            print("NAS: \(n["status"] ?? "")\((n["enabled"] as? Bool) == true ? " · copies after each sync" : " · auto-copy off")")
        }
        if s["syncing"] as? Bool == true { print("A sync is running — `r5sync progress`.") }
        if let d = s["diagnosis"] as? String { print("\n⚠️  \(d)") }
        if let w = s["warning"] as? String { print("\n\(w)") }
    }

    // MARK: app + HTTP plumbing

    private func waitSettled(timeout: TimeInterval) -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        var last: [String: Any] = [:]
        while Date() < deadline {
            if let s = get("/status") {
                last = s
                if s["settled"] as? Bool == true || s["syncing"] as? Bool == true { return s }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        return last
    }

    func ensureApp(launch: Bool = true) {
        if ping() { return }
        guard launch else { fail("R5 Sync app is not running (start it, or run `r5sync status`)", code: 2) }
        var appURL = Bundle.main.bundleURL
        if appURL.pathExtension != "app" { appURL = URL(fileURLWithPath: "/Applications/R5 Sync.app") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", appURL.path]   // background launch, doesn't steal focus
        try? p.run(); p.waitUntilExit()
        for _ in 0..<40 { if ping() { return }; Thread.sleep(forTimeInterval: 0.5) }
        fail("Couldn't start R5 Sync app at \(appURL.path)", code: 2)
    }

    private func ping() -> Bool { get("/help") != nil }

    func get(_ path: String) -> [String: Any]? { request("GET", path).1 }

    func request(_ method: String, _ path: String, body: [String: Any]? = nil) -> (Int, [String: Any]?) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(ControlServer.port)\(path)")!)
        req.httpMethod = method
        // Routes that do their work before answering (looks, format, update check) get longer.
        req.timeoutInterval = ["/library/variants", "/library/variants/adopt", "/format", "/update/check"].contains(path) ? 600 : 10
        if let body { req.httpBody = try? JSONSerialization.data(withJSONObject: body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let sem = DispatchSemaphore(value: 0)
        var result: (Int, [String: Any]?) = (0, nil)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            result = (code, code == 0 ? nil : obj)
            sem.signal()
        }.resume()
        sem.wait()
        return result
    }

    private func emitOrPrint(_ obj: [String: Any], _ text: ([String: Any]) -> String) {
        if json { emit(obj) } else { print(text(obj)) }
    }

    private func emit(_ obj: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) { print(s) }
    }

    private func fail(_ msg: String, code: Int32) -> Never {
        if json { emit(["type": "error", "error": msg]) } else { FileHandle.standardError.write(Data((msg + "\n").utf8)) }
        exit(code)
    }
}


extension String {
    func ifEmpty(_ alt: String) -> String { isEmpty ? alt : self }
}
