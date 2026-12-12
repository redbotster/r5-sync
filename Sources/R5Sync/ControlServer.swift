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
    private var listener: NWListener?

    init(engine: SyncEngine) { self.engine = engine }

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
                    let (code, body) = self.route(req)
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
                                        "POST /sync", "POST /nas", "POST /cancel", "POST /rescan", "POST /config"]])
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
            engine.sync(range: range)
            return (202, ["started": true, "range": (range ?? engine.activeRange).json])
        case ("POST", "/nas"):
            if engine.syncing { return (409, ["started": false, "error": "A sync is already running"]) }
            if engine.nasTarget == nil { return (400, ["error": "No NAS set up. POST /config {\"nas_url\": \"smb://host/Share\"}"]) }
            Task { await engine.mirrorNow() }
            return (202, ["started": true, "target": engine.nasTarget!.label])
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
            if let p = obj["range_preset"] as? String {
                guard let rp = RangePreset(rawValue: p), rp != .custom else {
                    return (400, ["error": "range_preset must be one of all, last24h, last48h, last7d"])
                }
                engine.rangePreset = rp
            }
            return (200, engine.statusJSON())
        default:
            return (404, ["error": "Unknown endpoint \(r.method) \(r.path)"])
        }
    }
}

private struct HTTPRequest {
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
