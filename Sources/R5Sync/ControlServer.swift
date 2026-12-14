import AppKit
import Foundation
import Network

/// Tiny localhost-only HTTP API so scripts and AI agents can drive the running app.
/// (The app holds the macOS camera permission, so control goes through it rather than
/// a separate process.)
///
///   GET  /status            sources, counts, settings, diagnosis
///   GET  /progress          current sync progress + last result
///   GET  /log?n=100         recent activity lines
///   POST /sync              start a sync (returns immediately)
///   POST /cancel            stop after the current file
///   POST /rescan            re-check sources
///   POST /config            JSON body: {"destination": "...", "organize_by_date": true, "auto_sync": false}
@MainActor
final class ControlServer {
    nonisolated static let port: UInt16 = 48751
    private let engine: SyncEngine
    private let library: LibraryEngine
    private let assistant: LibraryAssistant
    private var listener: NWListener?

    init(engine: SyncEngine, library: LibraryEngine, assistant: LibraryAssistant) {
        self.engine = engine; self.library = library; self.assistant = assistant
    }

    func start() {
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: Self.port)!)
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.handle(conn) }
            }
            l.stateUpdateHandler = { [weak self] st in
                Task { @MainActor in
                    if case .ready = st { self?.engine.info("Control API listening on http://127.0.0.1:\(Self.port)") }
                    if case .failed(let e) = st { self?.engine.warn("Control API failed: \(e)") }
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            engine.warn("Control API could not start: \(error.localizedDescription)")
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .main)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                var buf = buffer
                if let data { buf.append(data) }
                if let req = HTTPRequest(buf) {
                    var (code, body) = self.route(req)
                    if let d = body as? DeferredReply { (code, body) = await d.run() }
                    self.respond(conn, code: code, body: body)
                } else if done || error != nil || buf.count > 1_000_000 {
                    conn.cancel()
                } else {
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    private func respond(_ conn: NWConnection, code: Int, body: Any) {
        let json = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .prettyPrinted])) ?? Data("{}".utf8)
        let status = [200: "OK", 202: "Accepted", 400: "Bad Request", 404: "Not Found", 409: "Conflict"][code] ?? "OK"
        var head = "HTTP/1.1 \(code) \(status)\r\nContent-Type: application/json\r\n"
        head += "Content-Length: \(json.count + 1)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(json); out.append(0x0a)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func route(_ r: HTTPRequest) -> (Int, Any) {
        switch (r.method, r.path) {
        case ("GET", "/"), ("GET", "/help"):
            return (200, ["endpoints": ["GET /status", "GET /progress", "GET /log?n=100",
                                        "POST /sync", "POST /nas", "POST /cancel", "POST /rescan", "POST /config",
                                        "GET /library", "GET /library/photos?folder=&filter=&limit=",
                                        "POST /library/refresh", "POST /library/thumbnails", "POST /library/curate",
                                        "POST /library/export", "POST /library/edit", "POST /library/estimate",
                                        "POST /library/flag", "POST /library/xmp", "POST /library/cancel",
                                        "POST /library/settings", "POST /library/describe", "GET /library/search?q=",
                                        "GET /ai", "POST /ai", "POST /ai/presets", "POST /ai/presets/delete",
                                        "POST /assistant {prompt, reset}", "GET /assistant", "POST /assistant/stop"]])
        case ("GET", "/status"):
            var st = engine.statusJSON()
            // Optional preview of a range without changing settings: /status?since=48h
            if let sinceStr = r.query["since"], let since = DateRange.parseDate(sinceStr) {
                st["preview_range"] = DateRange(since: since).json
            }
            return (200, st)
        case ("GET", "/progress"):
            return (200, engine.progressJSON())
        case ("GET", "/log"):
            let n = Int(r.query["n"] ?? "") ?? 100
            return (200, ["lines": engine.log.suffix(n).map {
                ["time": ISO8601DateFormatter().string(from: $0.time), "level": "\($0.level)", "message": $0.text]
            }])
        case ("POST", "/sync"):
            if engine.syncing { return (409, ["started": false, "error": "A sync is already running"]) }
            // Optional body: {"since": "48h" | "7d" | "2026-12-10" | ISO-8601, "until": ...}
            var range: DateRange? = nil
            if let obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] {
                let since = (obj["since"] as? String).map { DateRange.parseDate($0) }
                let until = (obj["until"] as? String).map { DateRange.parseDate($0, endOfDay: true) }
                if since == .some(nil) || until == .some(nil) {
                    return (400, ["error": "Couldn't parse since/until. Use 48h, 7d, 2026-12-10 or ISO-8601."])
                }
                if since != nil || until != nil { range = DateRange(since: since ?? nil, until: until ?? nil) }
            }
            let o = ((try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any]) ?? [:]
            if let to = o["to"] as? String {
                // Direct sync: straight to the NAS (or a folder), bypassing the local library. Defaults to all dates.
                if to == "nas" && engine.nasTarget == nil { return (400, ["error": "No NAS set up"]) }
                let job = SyncEngine.DirectSync(toNAS: to == "nas", path: to == "nas" ? nil : to,
                                                since: range?.since, until: range?.until)
                Task { await engine.syncDirect(job) }
                return (202, ["started": true, "to": to, "range": DateRange(since: job.since, until: job.until).json])
            }
            engine.sync(range: range)
            return (202, ["started": true, "range": (range ?? engine.activeRange).json])
        case ("POST", "/nas"):
            if engine.syncing { return (409, ["started": false, "error": "A sync is already running"]) }
            if engine.nasTarget == nil { return (400, ["error": "No NAS set up. POST /config {\"nas_url\": \"smb://host/Share\"}"]) }
            Task { await engine.mirrorNow() }
            return (202, ["started": true, "target": engine.nasTarget!.label])
        case ("POST", "/backup"):
            if engine.syncing { return (409, ["started": false, "error": "A sync is already running"]) }
            if engine.nasTarget == nil && engine.extraBackups.isEmpty { return (400, ["error": "No NAS or backup folder set up"]) }
            Task { await engine.backupNow() }
            return (202, ["started": true])
        case ("GET", "/update"):
            return (200, Updater.shared.json)
        case ("POST", "/update/check"):
            return (200, DeferredReply { _ = await Updater.shared.check(); return (200, Updater.shared.json) })
        case ("GET", "/issues"):
            return (200, ["issues": engine.issues.map(\.json)])
        case ("POST", "/retry"):
            if engine.syncing { return (409, ["started": false, "error": "A sync is already running"]) }
            let n = engine.issues.filter { $0.kind == .failed }.count
            if n == 0 { return (200, ["started": false, "message": "No failed files to retry"]) }
            Task { await engine.retryFailed() }
            return (202, ["started": true, "files": n])
        case ("POST", "/check"), ("GET", "/check"), ("POST", "/format"):
            let obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            let want = obj["source"] as? String ?? r.query["source"]
            guard let src = engine.sources.first(where: { want == nil ? $0.kind == .card : ($0.id == want || $0.displayName == want) })
                    ?? (want == nil ? engine.sources.first : nil) else { return (404, ["error": "No such card or camera connected"]) }
            if r.method == "GET" {
                return (200, ["source": src.id, "check": engine.deepChecks[src.id]?.json ?? NSNull(),
                              "format_blocked": engine.formatBlocker(sourceID: src.id) as Any? ?? NSNull()])
            }
            if r.path == "/check" {
                if engine.syncing { return (409, ["started": false, "error": "A sync is already running"]) }
                Task { await engine.deepCheck(sourceID: src.id) }
                return (202, ["started": true, "source": src.id])
            }
            let eng = self.engine, confirm = obj["confirm"] as? String ?? "", id = src.id
            return (200, DeferredReply {
                let res = await eng.formatCard(sourceID: id, confirmName: confirm)
                return (res.ok ? 200 : 409, ["ok": res.ok, "message": res.message])
            })
        case ("POST", "/verify"):
            if engine.syncing { return (409, ["started": false, "error": "A sync is already running"]) }
            let obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            let nas = obj["nas"] as? Bool ?? false
            Task { engine.lastVerify = await engine.verifyLibrary(nas: nas) }
            return (202, ["started": true, "nas": nas])
        case ("GET", "/verify"):
            return (200, engine.lastVerify ?? ["result": NSNull()])
        case ("GET", "/safety"):
            if r.query["refresh"] != nil { Task { await engine.checkSafety() } }
            return (200, ["sources": engine.sources.map { s in
                ["id": s.id, "name": s.displayName, "safety": engine.safety[s.id]?.json ?? NSNull()] as [String: Any] }])
        case ("POST", "/cancel"):
            engine.cancel()
            return (200, ["cancelling": engine.syncing])
        case ("POST", "/rescan"):
            engine.rescan()
            return (202, ["rescanning": true])
        case ("POST", "/config"):
            if engine.syncing { return (409, ["error": "Can't change settings during a sync"]) }
            guard let obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] else {
                return (400, ["error": "Body must be a JSON object"])
            }
            if let d = obj["destination"] as? String {
                engine.destination = URL(fileURLWithPath: (d as NSString).expandingTildeInPath)
            }
            if let b = obj["organize_by_date"] as? Bool { engine.organizeByDate = b }
            if let b = obj["auto_sync"] as? Bool { engine.autoSync = b }
            if let u = obj["nas_url"] as? String {
                if u.isEmpty { engine.nasTarget = nil; engine.nasEnabled = false }
                else if u.hasPrefix("/") {
                    guard let t = NASTarget.from(pickedFolder: URL(fileURLWithPath: u)) else {
                        return (400, ["error": "\(u) isn't inside a mounted network share"])
                    }
                    engine.nasTarget = t
                } else {
                    guard let url = URL(string: u), ["smb", "afp", "nfs"].contains(url.scheme ?? "") else {
                        return (400, ["error": "nas_url must be smb://host/Share (or a path inside a mounted share)"])
                    }
                    engine.nasTarget = NASTarget(shareURL: url, subpath: (obj["nas_subpath"] as? String) ?? "")
                }
            }
            if let b = obj["nas_enabled"] as? Bool { engine.nasEnabled = b && engine.nasTarget != nil }
            if let list = obj["extra_backups"] as? [[String: Any]] {
                engine.extraBackups = list.compactMap { d in
                    guard let p = d["path"] as? String, !p.isEmpty else { return nil }
                    return ExtraBackup(path: (p as NSString).expandingTildeInPath,
                                       mode: ExtraBackup.Mode(rawValue: d["mode"] as? String ?? "") ?? .everything,
                                       enabled: d["enabled"] as? Bool ?? true)
                }
            }
            if let b = obj["verify_checksums"] as? Bool { engine.verifyChecksums = b }
            if let b = obj["notifications"] as? Bool { Notifier.enabled = b }
            if let p = obj["range_preset"] as? String {
                guard let rp = RangePreset(rawValue: p), rp != .custom else {
                    return (400, ["error": "range_preset must be one of all, last24h, last48h, last7d"])
                }
                engine.rangePreset = rp
            }
            return (200, engine.statusJSON())
        default:
            if r.path.hasPrefix("/library") || r.path == "/google" || r.path == "/config/enhance" { return libraryRoute(r) }
            if r.path.hasPrefix("/ai") || r.path.hasPrefix("/assistant") { return aiRoute(r) }
            return (404, ["error": "Unknown endpoint \(r.method) \(r.path)"])
        }
    }
}

extension ControlServer {
    /// Resolves the photos a request targets: {"paths": [...]} or {"folder": "2026-12-12", "filter": "picks"}.
    static func enhanceOptions(_ obj: [String: Any]) -> EnhanceOptions {
        var o = EnhanceOptions()
        if let p = (obj["provider"] as? String).flatMap(EnhanceOptions.Provider.init(rawValue:)) { o.provider = p }
        if let s = (obj["strength"] as? String).flatMap(EnhanceOptions.Strength.init(rawValue:)) { o.strength = s }
        if let q = (obj["quality"] as? String).flatMap(EnhanceOptions.Quality.init(rawValue:)) { o.quality = q }
        if let f = obj["faces"] as? Bool { o.faces = f }
        if let v = obj["plan"] as? Bool { o.plan = v }
        if let v = obj["check"] as? Bool { o.check = v }
        if let v = obj["look"] as? Bool { o.look = v }
        if let u = obj["upscale"] as? Int { o.upscale = u == 2 ? 2 : 1 }
        if let v = obj["from_raw"] as? Bool { o.fromRAW = v }
        if let f = (obj["format"] as? String).flatMap(OutputFormat.init(rawValue:)) { o.format = f }
        return o
    }

    private func targets(_ obj: [String: Any]) -> [String] {
        if let paths = obj["paths"] as? [String], !paths.isEmpty { return paths.filter { library.catalog[$0] != nil } }
        let filter = LibraryFilter(rawValue: obj["filter"] as? String ?? "all") ?? .all
        return library.records(folder: obj["folder"] as? String, filter: filter).map(\.rel)
    }

    fileprivate func libraryRoute(_ r: HTTPRequest) -> (Int, Any) {
        let obj = ((try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any]) ?? [:]
        let busy: (Int, Any) = (409, ["error": "A library job is running", "job": (library.job?.json as Any?) ?? NSNull()])
        switch (r.method, r.path) {
        case ("GET", "/library"):
            return (200, library.summaryJSON())
        case ("GET", "/library/photos"):
            let filter = LibraryFilter(rawValue: r.query["filter"] ?? "all") ?? .all
            var recs = library.records(folder: r.query["folder"].flatMap { $0.isEmpty ? nil : $0 }, filter: filter)
            if let n = Int(r.query["limit"] ?? "") { recs = Array(recs.prefix(n)) }
            return (200, ["count": recs.count, "photos": recs.map(library.recordJSON)])
        case ("POST", "/library/refresh"):
            library.refresh(); return (202, ["refreshing": true])
        case ("POST", "/library/cancel"):
            library.cancel(); return (200, ["cancelling": library.busy])
        case ("POST", "/library/thumbnails"):
            if library.busy { return busy }
            let force = obj["force"] as? Bool ?? false
            Task { await library.buildThumbnails(rels: obj["paths"] as? [String], force: force) }
            return (202, ["started": true])
        case ("POST", "/library/curate"):
            if library.busy { return busy }
            let ai = obj["ai"] as? Bool ?? false
            if ai && !ClaudeClient.isConfigured { return (400, ["error": "No Claude API key configured"]) }
            Task { await library.curate(folder: obj["folder"] as? String, ai: ai) }
            return (202, ["started": true, "ai": ai])
        case ("POST", "/library/export"):
            if library.busy { return busy }
            let rels = targets(obj)
            if rels.isEmpty { return (400, ["error": "No photos matched"]) }
            var o = ExportOptions()
            if let m = obj["max_pixel"] as? Int { o.maxPixel = m > 0 ? m : nil }
            if obj["max_pixel"] is NSNull || obj["size"] as? String == "full" { o.maxPixel = nil }
            if let f = (obj["format"] as? String).flatMap(OutputFormat.init(rawValue:)) { o.format = f }
            if let q = obj["quality"] as? Double { o.quality = q }
            if let raw = obj["from_raw"] as? Bool { o.fromRAW = raw }
            if let d = obj["destination"] as? String, !d.isEmpty { o.destination = d }
            if let e = obj["use_edits"] as? Bool { o.useEdits = e }
            Task { await library.export(rels: rels, options: o) }
            return (202, ["started": true, "photos": rels.count, "folder": o.destination ?? "Exports/\(o.folderName)"])
        case ("POST", "/library/estimate"):
            let rels = targets(obj)
            if obj["action"] as? String == "ai-curate" {
                let e = library.aiCurateEstimate(folder: obj["folder"] as? String)
                return (200, ["photos": e.images, "usd": (e.usd * 100).rounded() / 100])
            }
            let eco = obj["economy"] as? Bool ?? false
            return (200, ["photos": rels.count, "usd": (library.aiEditEstimate(count: rels.count, economy: eco) * 100).rounded() / 100,
                          "economy": eco, "this_month_usd": (Spend.thisMonth * 100).rounded() / 100,
                          "monthly_limit_usd": Spend.monthlyLimit])
        case ("POST", "/library/edit"):
            if library.busy { return busy }
            if !ClaudeClient.isConfigured { return (400, ["error": "No Claude API key configured"]) }
            let rels = targets(obj)
            if rels.isEmpty { return (400, ["error": "No photos matched"]) }
            var o = AIEditOptions()
            o.instruction = obj["instruction"] as? String ?? ""
            if let c = obj["consistent"] as? Bool { o.consistentLook = c }
            if let m = obj["max_pixel"] as? Int { o.maxPixel = m > 0 ? m : nil }
            if let f = (obj["format"] as? String).flatMap(OutputFormat.init(rawValue:)) { o.format = f }
            o.preset = obj["preset"] as? String
            if let p = o.preset, AISettings.preset(named: p) == nil { return (400, ["error": "No preset named \(p)"]) }
            o.referencePath = obj["reference_path"] as? String
            o.economy = obj["economy"] as? Bool ?? false
            if obj["sample"] as? Bool == true {
                Task { await library.aiEditWithSample(rels: rels, options: o, sampleSize: obj["sample_size"] as? Int ?? 3) }
                return (202, ["started": true, "photos": rels.count, "sample": true, "next": "GET /library/edit/pending, then POST /library/edit/approve"])
            }
            Task { await library.aiEdit(rels: rels, options: o) }
            return (202, ["started": true, "photos": rels.count,
                          "estimated_usd": (library.aiEditEstimate(count: rels.count, economy: o.economy) * 100).rounded() / 100, "economy": o.economy])
        case ("POST", "/library/enhance"):
            // Final restoration pass → new copies in Edits/. Body: targets + {"provider":"mac"|"cloud",
            // "strength":"auto|light|medium|strong","quality":"best|fast","faces":bool,"plan":bool,"check":bool,"look":bool,"upscale":1|2}
            if library.busy { return busy }
            let rels = targets(obj)
            if rels.isEmpty { return (400, ["error": "No photos matched"]) }
            let o = Self.enhanceOptions(obj)
            if o.provider == .cloud && !CloudRestore.isConfigured { return (400, ["error": "No Replicate API token (Settings → AI, or REPLICATE_API_TOKEN)"]) }
            let est = library.enhanceEstimate(count: rels.count, options: o)
            if obj["estimate_only"] as? Bool == true {
                return (200, ["photos": rels.count, "estimated_usd": (est.usd * 100).rounded() / 100,
                              "seconds_each": Int(est.secondsEach), "download_bytes": est.downloadBytes])
            }
            Task { await library.enhance(rels: rels, options: o) }
            return (202, ["started": true, "photos": rels.count, "estimated_usd": (est.usd * 100).rounded() / 100,
                          "seconds_each": Int(est.secondsEach), "download_bytes": est.downloadBytes])
        case ("POST", "/config/enhance"):
            if let t = obj["replicate_token"] as? String { _ = CloudRestore.setToken(t.isEmpty ? nil : t) }
            if let m = obj["cloud_model"] as? String, m.contains("/") { SyncEngine.defaults.set(m, forKey: "cloudRestoreModel") }
            return (200, ["cloud_configured": CloudRestore.isConfigured, "cloud_model": CloudRestore.model])
        case ("GET", "/library/enhance/models"):
            let m = RestoreModels.shared
            return (200, ["installed": m.installed, "bytes_on_disk": m.bytesOnDisk, "folder": m.dir.path,
                          "available": RestoreModels.catalog.keys.sorted(), "cloud_configured": CloudRestore.isConfigured,
                          "cloud_model": CloudRestore.model])
        case ("POST", "/library/enhance/models"):
            if obj["remove"] as? Bool == true { RestoreModels.shared.remove(); return (200, ["removed": true]) }
            let names = (obj["faces"] as? Bool == true) ? RestoreModels.catalog.keys.sorted() : RestoreModels.restoreNames
            return (202, DeferredReply {
                do {
                    let lib = self.library; try await RestoreModels.shared.ensure(names) { msg in await MainActor.run { lib.say(msg) } }
                    return (200, ["installed": RestoreModels.shared.installed])
                } catch { return (500, ["error": error.localizedDescription]) }
            })
        case ("POST", "/library/render"):
            // Apply an explicit develop recipe (no AI, free) into a new copy in Edits/.
            guard let rel = obj["path"] as? String, library.catalog[rel] != nil else { return (400, ["error": "path must be a library photo"]) }
            let recipeObj = obj["recipe"] as? [String: Any] ?? [:]
            guard let rd = try? JSONSerialization.data(withJSONObject: recipeObj),
                  let recipe = try? JSONDecoder().decode(EditRecipe.self, from: rd) else { return (400, ["error": "bad recipe"]) }
            let lib = library
            Task {
                do {
                    let out = try await lib.rerender(original: rel, recipe: recipe.clamped())
                    let side: [String: Any] = ["original": rel, "instruction": "manual recipe", "model": "none",
                                               "recipe": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe.clamped()))) ?? [:],
                                               "created": ISO8601DateFormatter().string(from: Date())]
                    let su = lib.root.appendingPathComponent(out).deletingPathExtension().appendingPathExtension("json")
                    try? JSONSerialization.data(withJSONObject: side, options: [.prettyPrinted, .sortedKeys]).write(to: su)
                    lib.log?.info("Rendered \(out)")
                } catch { lib.log?.warn("Render failed: \(error.localizedDescription)") }
            }
            return (202, ["started": true, "note": "The new copy appears in the photo's edits list and in DAY/Edits/"])
        case ("POST", "/library/flag"):
            guard let f = (obj["flag"] as? String).flatMap({ $0 == "clear" ? UserFlag.none : UserFlag(rawValue: $0) }) else {
                return (400, ["error": "flag must be pick, hidden or clear"])
            }
            let rels = targets(obj)
            library.setFlag(f, for: rels)
            return (200, ["updated": rels.count])
        case ("POST", "/library/rate"):
            guard let n = obj["rating"] as? Int, (0...5).contains(n) else { return (400, ["error": "rating must be 0…5 (0 clears)"]) }
            let rels = targets(obj)
            library.setRating(n == 0 ? nil : n, for: rels)
            return (200, ["updated": rels.count])
        case ("POST", "/library/apply-recipe"):
            if library.busy { return busy }
            var recipe: EditRecipe?
            if let from = obj["from"] as? String { recipe = library.recipe(forEdit: from) }
            if let r = obj["recipe"], let d = try? JSONSerialization.data(withJSONObject: r) { recipe = try? JSONDecoder().decode(EditRecipe.self, from: d) }
            guard let recipe else { return (400, ["error": "Give \"recipe\" or \"from\" (an edited copy with a recipe .json)"]) }
            let rels = targets(obj)
            if rels.isEmpty { return (400, ["error": "No photos matched"]) }
            let geo = obj["geometry"] as? Bool ?? false
            Task { await library.applyRecipe(recipe, to: rels, includeGeometry: geo, source: obj["from"] as? String) }
            return (202, ["started": true, "photos": rels.count])
        case ("GET", "/library/level"):
            guard let p = r.query["path"] else { return (400, ["error": "path required"]) }
            return (200, ["straighten": Develop.levelAngle(library.previewURL(p)).map { $0 as Any } ?? NSNull()])
        case ("GET", "/google"):
            let g = GooglePhotos.shared
            return (200, ["configured": g.isConfigured, "signed_in": g.signedIn, "status": g.status,
                          "client_id": g.clientID.isEmpty ? NSNull() : g.clientID as Any,
                          "sign_in_url": g.pendingURL?.absoluteString as Any? ?? NSNull(), "albums": g.albumURLs])
        case ("POST", "/google"):
            // {"client_id","client_secret"} · {"sign_in":true, "open":bool} → consent URL · {"redirect_url"} finishes it · {"sign_out":true}
            let g = GooglePhotos.shared
            if let id = obj["client_id"] as? String { g.clientID = id }
            if let s = obj["client_secret"] as? String { g.clientSecret = s }
            if obj["sign_out"] as? Bool == true { g.signOut() }
            if let u = obj["redirect_url"] as? String {
                return (200, DeferredReply {
                    do { try await g.complete(redirectURL: u) } catch { return (400, ["error": error.localizedDescription]) }
                    return (200, ["signed_in": g.signedIn, "status": g.status])
                })
            }
            if obj["sign_in"] as? Bool == true {
                let open = obj["open"] as? Bool ?? true
                return (200, DeferredReply { do {
                    let url = try await g.beginSignIn()
                    if open { NSWorkspace.shared.open(url) }
                    return (200, ["sign_in_url": url.absoluteString,
                                  "next": "Approve in the browser. On another device, the last page (http://127.0.0.1:…) won't load: copy its address and POST it as redirect_url."])
                } catch { return (400, ["error": error.localizedDescription]) } })
            }
            return (200, ["configured": g.isConfigured, "signed_in": g.signedIn, "status": g.status])
        case ("POST", "/library/google-photos"):
            if library.busy { return busy }
            guard GooglePhotos.shared.signedIn else { return (400, ["error": "Not signed in to Google Photos (Settings → Sharing)"]) }
            let rels = targets(obj)
            if rels.isEmpty { return (400, ["error": "No photos matched"]) }
            let album = obj["album"] as? String ?? "R5 Sync"
            Task { await library.uploadToGooglePhotos(rels: rels, album: album) }
            return (202, ["started": true, "photos": rels.count, "album": album])
        case ("POST", "/library/location"):
            if library.busy { return busy }
            switch obj["location"] as? String {
            case "local": library.setRoot(engine.destination)
            case "nas":
                guard let t = engine.nasTarget, let m = t.mountedRoot() else { return (400, ["error": "The NAS isn't connected"]) }
                library.setRoot(t.subpath.isEmpty ? m : m.appendingPathComponent(t.subpath, isDirectory: true))
            default: return (400, ["error": "location must be local or nas"])
            }
            return (200, ["root": library.catalog.root.path])
        case ("POST", "/library/person"):
            if library.busy { return busy }
            guard let rel = obj["path"] as? String, library.catalog[rel] != nil else { return (400, ["error": "path must be a library photo"]) }
            Task {
                _ = await library.findPerson(in: rel, faceIndex: obj["face"] as? Int)
                if let n = obj["name"] as? String, !n.isEmpty { library.namePerson(in: rel, name: n, faceIndex: obj["face"] as? Int ?? 0) }
            }
            return (202, ["started": true, "note": "poll GET /library/person for the matches"])
        case ("GET", "/library/person"):
            guard let m = library.personMatches else { return (200, ["matches": NSNull()]) }
            return (200, ["anchor": m.anchor, "name": m.label, "count": m.rels.count, "paths": m.rels])
        case ("POST", "/library/undo"):
            library.undo(); return (200, ["ok": true])
        case ("GET", "/library/search") where r.query["everywhere"] != nil:
            let nas = engine.nasTarget?.mountedRoot().map { root in engine.nasTarget!.subpath.isEmpty ? root : root.appendingPathComponent(engine.nasTarget!.subpath) }
            let hits = library.searchEverywhere(r.query["q"] ?? "", otherRoots: [nas, engine.destination].compactMap { $0 })
            return (200, ["count": hits.count, "photos": hits.prefix(Int(r.query["limit"] ?? "") ?? 200).map { h -> [String: Any] in
                var j = h.root == library.root ? library.recordJSON(h.record) : ["path": h.record.rel, "caption": h.record.caption ?? NSNull()]
                j["location"] = h.location; j["root"] = h.root.path; return j }])
        case ("GET", "/library/shoots"):
            return (200, ["shoots": library.shoots.map(\.json)])
        case ("POST", "/library/shoots/name"):
            if library.busy { return busy }
            Task { await library.nameShoots(all: obj["all"] as? Bool ?? false) }
            return (202, ["started": true])
        case ("POST", "/library/shoots/rename"):
            guard let id = obj["id"] as? String else { return (400, ["error": "id (first day folder) required"]) }
            library.renameShoot(id, to: obj["name"] as? String)
            return (200, ["ok": true])
        case ("GET", "/library/review"):
            let t = library.tasteProgress
            return (200, ["picks": t.picks, "hides": t.hides, "needed_each": t.needed,
                          "taste_active": t.picks >= t.needed && t.hides >= t.needed,
                          "unreviewed": library.reviewQueue(folder: r.query["folder"]).count])
        case ("POST", "/library/edit-scene"):
            if library.busy { return busy }
            if !ClaudeClient.isConfigured { return (400, ["error": "No Claude API key configured"]) }
            guard let rel = obj["path"] as? String, library.catalog[rel] != nil else { return (400, ["error": "path must be a library photo"]) }
            var o = AIEditOptions(); o.instruction = obj["instruction"] as? String ?? ""; o.preset = obj["preset"] as? String
            Task { await library.aiEditScene(of: rel, options: o) }
            return (202, ["started": true])
        case ("POST", "/library/variants"):
            if library.busy { return busy }
            if !ClaudeClient.isConfigured { return (400, ["error": "No Claude API key configured"]) }
            guard let rel = obj["path"] as? String, library.catalog[rel] != nil else { return (400, ["error": "path must be a library photo"]) }
            let lib = library, hint = obj["hint"] as? String ?? ""
            return (200, DeferredReply {
                let looks = await lib.makeVariants(for: rel, hint: hint)
                lib.variants = (rel, looks)
                return (looks.isEmpty ? 409 : 200, ["path": rel, "looks": looks.enumerated().map { i, v in
                    ["index": i, "name": v.name, "summary": v.summary, "preview": v.preview.path,
                     "recipe": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(v.recipe))) ?? [:]] as [String: Any] }])
            })
        case ("POST", "/library/variants/adopt"):
            guard let v = library.variants, let i = obj["index"] as? Int, v.looks.indices.contains(i) else {
                return (400, ["error": "Make variants first, then pass index 0–2"]) }
            let lib = library, preset = obj["preset_name"] as? String
            return (200, DeferredReply {
                let out = await lib.adoptVariant(v.looks[i], for: v.rel, presetName: preset)
                return (out == nil ? 409 : 200, ["edit": out as Any? ?? NSNull(), "preset": preset as Any? ?? NSNull()])
            })
        case ("GET", "/library/edit/pending"):
            guard let p = library.pendingBatch else { return (200, ["pending": NSNull()]) }
            return (200, ["pending": ["sample": p.sample, "remaining": p.remaining.count, "sample_usd": p.sampleCostUSD,
                                      "estimate_usd": (p.estimateUSD * 100).rounded() / 100,
                                      "sample_edits": p.sample.compactMap { library.catalog[$0]?.edits.last }]])
        case ("POST", "/library/edit/approve"):
            if library.busy { return busy }
            guard library.pendingBatch != nil else { return (400, ["error": "Nothing waiting for approval"]) }
            if obj["discard"] as? Bool == true { library.pendingBatch = nil; return (200, ["discarded": true]) }
            Task { await library.approvePendingBatch(economy: obj["economy"] as? Bool ?? true) }
            return (202, ["started": true])
        case ("POST", "/library/gallery"):
            if library.busy { return busy }
            let rels = targets(obj)
            if rels.isEmpty { return (400, ["error": "No photos matched"]) }
            let title = obj["title"] as? String ?? "Gallery"
            let dest = (obj["destination"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            Task { _ = await library.makeGallery(rels: rels, title: title, destination: dest) }
            return (202, ["started": true, "photos": rels.count])
        case ("GET", "/library/search"):
            let filter = LibraryFilter(rawValue: r.query["filter"] ?? "all") ?? .all
            let res = library.search(r.query["q"] ?? "", folder: r.query["folder"], filter: filter)
            return (200, ["count": res.count, "photos": res.prefix(Int(r.query["limit"] ?? "") ?? 200).map(library.recordJSON)])
        case ("POST", "/library/describe"):
            if library.busy { return busy }
            if !ClaudeClient.isConfigured { return (400, ["error": "No Claude API key configured"]) }
            let rels = targets(obj)
            if rels.isEmpty { return (400, ["error": "No photos matched"]) }
            Task { await library.describe(rels: rels) }
            return (202, ["started": true, "photos": rels.count])
        case ("POST", "/library/scenes"):
            if library.busy { return busy }
            if !ClaudeClient.isConfigured { return (400, ["error": "No Claude API key configured"]) }
            Task { await library.nameScenes(folder: obj["folder"] as? String) }
            return (202, ["started": true])
        case ("GET", "/library/scenes"):
            return (200, ["names": library.sceneNames])
        case ("POST", "/library/xmp"):
            if library.busy { return busy }
            Task { await library.writeXMP(folder: obj["folder"] as? String) }
            return (202, ["started": true])
        case ("POST", "/library/settings"):
            if let k = obj["anthropic_api_key"] as? String { Task.detached { ClaudeClient.Keychain.write(k) } }
            if let b = obj["auto_thumbnails"] as? Bool { library.autoThumbnails = b }
            if let b = obj["auto_curate"] as? Bool { library.autoCurate = b }
            if let b = obj["auto_ai_curate"] as? Bool { library.autoAICurate = b }
            return (200, library.summaryJSON())
        default:
            return (404, ["error": "Unknown endpoint \(r.method) \(r.path)"])
        }
    }
}

extension ControlServer {
    fileprivate func aiRoute(_ r: HTTPRequest) -> (Int, Any) {
        let obj = ((try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any]) ?? [:]
        switch (r.method, r.path) {
        case ("POST", "/ai/ui"):
            // {"tab": "import" | "library"} or {"nav": "import" | "c:best" | "d:2026-12-12"}
            if let t = (obj["nav"] as? String) ?? (obj["tab"] as? String) {
                NotificationCenter.default.post(name: .r5Navigate, object: t)
                NSApp.activate(ignoringOtherApps: true)
            }
            var out: [String: Any] = ["nav": SyncEngine.defaults.string(forKey: "uiNav") ?? "import"]
            if let rel = obj["open"] as? String { NotificationCenter.default.post(name: .r5OpenPhoto, object: rel) }
            if obj["close"] as? Bool == true { NotificationCenter.default.post(name: .r5OpenPhoto, object: nil) }
            if let c = obj["compare"] as? [String] { NotificationCenter.default.post(name: .r5OpenPhoto, object: c) }
            // Viewer: {"zoom":"actual"|"fit"|"in"|"out"}, {"step":1|-1}
            if let z = obj["zoom"] as? String { NotificationCenter.default.post(name: .r5ViewerCommand, object: "zoom:" + z) }
            if let sh = obj["sheet"] as? String { NotificationCenter.default.post(name: .r5ViewerCommand, object: "sheet:" + sh) }
            if let st = obj["step"] as? Int { NotificationCenter.default.post(name: .r5ViewerCommand, object: "step:\(st)") }
            if let st = obj["stack"] as? Bool { SyncEngine.defaults.set(st, forKey: "stackBursts") }
            if let px = obj["scroll_test"] as? Int {
                // Scrolls the largest scroll view in the main window by `px` points over ~`frames` display frames and
                // reports how long each step took on the main thread (a scroll-smoothness benchmark for agents).
                let frames = obj["frames"] as? Int ?? 120
                return (200, DeferredReply { await ScrollBench.run(pixels: px, frames: frames) })
            }
            if let path = obj["snapshot"] as? String {
                // One PNG per visible window (main window first, then sheets/panels): path, path-1, path-2…
                var saved: [String] = []
                let wins = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0.frame.width > 200 }
                    .sorted { ($0.title == "R5 Sync" ? 0 : 1) < ($1.title == "R5 Sync" ? 0 : 1) }
                for (i, win) in wins.enumerated() {
                    guard let view = win.contentView?.superview ?? win.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let dest = i == 0 ? path : (path as NSString).deletingPathExtension + "-\(i).png"
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: dest)); saved.append(dest)
                    }
                }
                out["snapshots"] = saved
            }
            return (200, out)
        case ("GET", "/ai"):
            return (200, AISettings.json)
        case ("POST", "/ai"):
            if let k = obj["api_key"] as? String { ClaudeClient.setStored(!k.isEmpty); Task.detached { ClaudeClient.Keychain.write(k) } }
            if let m = obj["model"] as? String {
                guard ClaudeClient.models.contains(where: { $0.0 == m }) else { return (400, ["error": "Unknown model \(m)"]) }
                SyncEngine.defaults.set(m, forKey: "aiModel")
            }
            if let h = obj["house_style"] as? String { AISettings.houseStyle = h }
            if let m = obj["small_model"] as? String {
                guard ClaudeClient.models.contains(where: { $0.0 == m }) else { return (400, ["error": "Unknown model \(m)"]) }
                SyncEngine.defaults.set(m, forKey: "aiSmallModel")
            }
            if let l = obj["monthly_limit_usd"] as? Double { Spend.monthlyLimit = l }
            else if let l = obj["monthly_limit_usd"] as? Int { Spend.monthlyLimit = Double(l) }
            for (k, v) in obj["prompts"] as? [String: Any] ?? [:] where ["edit", "curate", "assistant"].contains(k) {
                AISettings.setPrompt(k, (v as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
            return (200, AISettings.json)
        case ("POST", "/ai/presets"):
            guard let n = obj["name"] as? String, let i = obj["instruction"] as? String else {
                return (400, ["error": "name and instruction required"])
            }
            AISettings.savePreset(.init(name: n, instruction: i, referencePath: obj["reference_path"] as? String))
            return (200, AISettings.json)
        case ("POST", "/ai/presets/delete"):
            AISettings.deletePreset(obj["name"] as? String ?? "")
            return (200, AISettings.json)
        case ("GET", "/assistant"):
            return (200, assistantJSON())
        case ("POST", "/assistant"):
            if assistant.running { return (409, ["error": "The assistant is busy"]) }
            if obj["reset"] as? Bool == true { assistant.reset() }
            guard let p = obj["prompt"] as? String, !p.isEmpty else { return (200, assistantJSON()) }
            if !ClaudeClient.isConfigured { return (400, ["error": "No Claude API key configured"]) }
            let start = assistant.transcript.count
            Task { await assistant.ask(p) }
            return (202, ["started": true, "transcript_from": start])
        case ("POST", "/assistant/stop"):
            assistant.stop(); return (200, ["stopping": assistant.running])
        default:
            return (404, ["error": "Unknown endpoint \(r.method) \(r.path)"])
        }
    }

    private func assistantJSON() -> [String: Any] {
        ["running": assistant.running, "cost_usd": (assistant.costUSD * 100).rounded() / 100,
         "transcript": assistant.transcript.map { e -> [String: Any] in
            let kind: String
            switch e.kind { case .user: kind = "user"; case .assistant: kind = "assistant"; case .tool: kind = "tool"; case .error: kind = "error" }
            return ["kind": kind, "text": e.text]
         }]
    }
}

/// A route whose answer needs async work (e.g. formatting a card); the server awaits it before replying.
struct DeferredReply { let run: @MainActor () async -> (Int, Any) }

fileprivate struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let body: Data

    init?(_ data: Data) {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<sep.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }
        var length = 0
        for l in lines.dropFirst() where l.lowercased().hasPrefix("content-length:") {
            length = Int(l.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let bodyStart = sep.upperBound
        guard data.count - bodyStart >= length else { return nil }
        body = data[bodyStart..<(bodyStart + length)]
        method = String(parts[0])
        let comps = URLComponents(string: String(parts[1]))
        path = comps?.path ?? "/"
        query = Dictionary((comps?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }
}

extension Notification.Name {
    /// Object: a library-relative path to open in the viewer, or nil to close it.
    static let r5OpenPhoto = Notification.Name("r5OpenPhoto")
    static let r5ViewerCommand = Notification.Name("r5ViewerCommand")
}


@MainActor
enum ScrollBench {
    static func run(pixels: Int, frames: Int) async -> (Int, Any) {
        guard let win = NSApp.windows.first(where: { $0.isVisible && $0.title == "R5 Sync" }) ?? NSApp.mainWindow,
              let root = win.contentView else { return (400, ["error": "No window"]) }
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, (s.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        walk(root)
        guard let sv = best else { return (400, ["error": "No scroll view"]) }
        let clip = sv.contentView
        let step = CGFloat(pixels) / CGFloat(max(frames, 1))
        var times: [Double] = []
        let start = Date()
        for _ in 0..<frames {
            let t = Date()
            var o = clip.bounds.origin
            o.y = min(max(0, o.y + step), max(0, (sv.documentView?.frame.height ?? 0) - clip.bounds.height))
            clip.scroll(to: o); sv.reflectScrolledClipView(clip)
            win.displayIfNeeded()
            CATransaction.flush()
            times.append(Date().timeIntervalSince(t) * 1000)
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        let sorted = times.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : (sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] * 10).rounded() / 10 }
        let avg: Double = times.reduce(0, +) / Double(max(times.count, 1))
        let slow: Int = times.filter { $0 > 16.7 }.count
        let total: Double = Date().timeIntervalSince(start)
        var out: [String: Any] = ["frames": times.count]
        out["avg_ms"] = (avg * 10).rounded() / 10
        out["p50_ms"] = pct(0.5); out["p90_ms"] = pct(0.9); out["max_ms"] = pct(1.0)
        out["over_16ms"] = slow
        out["total_s"] = (total * 100).rounded() / 100
        out["offset"] = Double(clip.bounds.origin.y)
        out["content_height"] = Double(sv.documentView?.frame.height ?? 0)
        return (200, out)
    }
}
