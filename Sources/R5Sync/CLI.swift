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
      r5sync nas      [--json]                   Copy the local library to the NAS now (skips what's already there)
      r5sync progress [--json]                   Progress of a running sync
      r5sync cancel                              Stop after the current file
      r5sync log      [--json] [-n N]            Recent activity
      r5sync config   [--json] [--dest PATH] [--by-date | --flat] [--auto-sync on|off]
                      [--range all|last24h|last48h|last7d]
                      [--nas-url smb://host/Share | /Volumes/Share/folder | ""] [--nas on|off]
      r5sync diagnose [--json]                   USB bus vs. camera-service check
      r5sync help

    --json  Machine-readable output. `sync --json` prints one JSON object per line
            ({"type":"progress"|"result", ...}); the last line is always the result.

    The same API is available directly: curl http://127.0.0.1:\(ControlServer.port)/status
    (GET /status /progress /log  ·  POST /sync /cancel /rescan /config)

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
            if let a = value("--auto-sync") {
                guard ["on", "off"].contains(a) else { fail("--auto-sync takes on|off", code: 64) }
                body["auto_sync"] = a == "on"
            }
            if ping() {
                let (code, r) = body.isEmpty ? (200, get("/status")) : request("POST", "/config", body: body)
                if code != 200 { fail(r?["error"] as? String ?? "config failed", code: 2) }
                let cfg = ["destination": r?["destination"] ?? "", "organize_by_date": r?["organize_by_date"] ?? true,
                           "auto_sync": r?["auto_sync"] ?? false, "range_preset": r?["range_preset"] ?? "all",
                           "nas": r?["nas"] ?? NSNull()]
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

        default:
            fail("Unknown command '\(cmd)'.\n\n" + Self.usage, code: 64)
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

    private func ensureApp(launch: Bool = true) {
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

    private func get(_ path: String) -> [String: Any]? { request("GET", path).1 }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) -> (Int, [String: Any]?) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(ControlServer.port)\(path)")!)
        req.httpMethod = method
        req.timeoutInterval = 10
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

    private func emit(_ obj: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) { print(s) }
    }

    private func fail(_ msg: String, code: Int32) -> Never {
        if json { emit(["type": "error", "error": msg]) } else { FileHandle.standardError.write(Data((msg + "\n").utf8)) }
        exit(code)
    }
}
