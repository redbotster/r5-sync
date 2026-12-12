import Foundation
import Security
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Minimal Claude Messages API client (raw HTTP — there is no official Swift SDK).
/// Used for AI edits and AI curation. Every call returns schema-validated JSON via structured outputs.
struct ClaudeClient {
    /// Model is a user setting (AI settings); Claude Opus 5.5 by default.
    static var model: String {
        SyncEngine.defaults.string(forKey: "aiModel").flatMap { $0.isEmpty ? nil : $0 } ?? "claude-opus-5-5"
    }
    static let models = [("claude-opus-5-5", "Claude Opus 5.5 (best)"), ("claude-sonnet-5-5", "Claude Sonnet 5.5 (faster, cheaper)"),
                         ("claude-haiku-5-5", "Claude Haiku 5.5 (cheapest)")]
    /// Model for small, high-volume jobs (captions, scene names). Claude Haiku 5.5 by default.
    static var smallModel: String {
        SyncEngine.defaults.string(forKey: "aiSmallModel").flatMap { $0.isEmpty ? nil : $0 } ?? "claude-haiku-5-5"
    }
    /// $ per million tokens (input, output) for the selected model.
    static var prices: (Double, Double) { prices(for: model) }
    static func prices(for m: String) -> (Double, Double) {
        switch m {
        case "claude-sonnet-5-5": return (2, 10)
        case "claude-haiku-5-5": return (0.10, 0.50)
        default: return (4, 20)
        }
    }
    /// Cost of one response: cache reads at 5 % of input price, cache writes at 125 %, batch at half price.
    static func usd(_ u: Usage) -> Double {
        let p = prices(for: u.model ?? model)
        let input = Double(u.inputTokens) + Double(u.cacheRead) * 0.05 + Double(u.cacheWrite) * 1.25
        return (input / 1e6 * p.0 + Double(u.outputTokens) / 1e6 * p.1) * (u.batch ? 0.5 : 1)
    }
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let batchEndpoint = URL(string: "https://api.anthropic.com/v1/messages/batches")!
    static let apiVersion = "2026-10-21"

    enum Auth { case apiKey(String), bearer(String) }

    struct Usage {
        var inputTokens = 0         // uncached input
        var outputTokens = 0
        var cacheRead = 0
        var cacheWrite = 0
        var model: String? = nil
        var batch = false
    }

    let auth: Auth
    /// Label for the spend ledger (edit, curate, captions, scenes, assistant…).
    var feature = "other"
    /// Overrides the user's model for this client (e.g. Haiku for captions).
    var modelOverride: String? = nil
    var effectiveModel: String { modelOverride ?? Self.model }

    init(auth: Auth, feature: String = "other", model: String? = nil) {
        self.auth = auth; self.feature = feature; self.modelOverride = model
    }

    // MARK: Credentials

    private static let authLock = NSLock()
    nonisolated(unsafe) private static var cachedKey: String?
    /// Whether the Keychain holds a key. Checked once in the background at launch: even an attributes-only Keychain
    /// query can wait behind a macOS permission dialog, so the UI and API never touch the Keychain directly.
    nonisolated(unsafe) private static var storedKey = false

    static func warmUp() {
        Task.detached {
            let has = Keychain.exists()
            authLock.lock(); storedKey = has; authLock.unlock()
        }
    }

    /// ANTHROPIC_API_KEY → Keychain → `ant auth login` profile (if the `ant` CLI is installed).
    /// Reading the Keychain can show a macOS permission prompt, so this blocks: call it off the main thread
    /// (use `auth()`), and the key is cached for the rest of the session.
    static func resolveAuth() -> Auth? {
        // ANTHROPIC_API_KEY wins, like the official SDKs, so scripts can override the stored key.
        if let k = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !k.isEmpty { return .apiKey(k) }
        authLock.lock(); var key = cachedKey; authLock.unlock()
        if key == nil, let k = Keychain.read(), !k.isEmpty {   // may wait on a macOS prompt: no lock held
            key = k
            authLock.lock(); cachedKey = k; storedKey = true; authLock.unlock()
        }
        if let key { return .apiKey(key) }
        if let k = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !k.isEmpty { return .apiKey(k) }
        for path in ["/opt/homebrew/bin/ant", "/usr/local/bin/ant", NSHomeDirectory() + "/.local/bin/ant"]
        where FileManager.default.isExecutableFile(atPath: path) {
            let p = Process(); let out = Pipe()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["auth", "print-credentials", "--access-token"]
            p.standardOutput = out; p.standardError = Pipe()
            if (try? p.run()) != nil {
                p.waitUntilExit()
                let tok = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if p.terminationStatus == 0, !tok.isEmpty { return .bearer(tok) }
            }
        }
        return nil
    }

    /// Resolves credentials on a background thread (a Keychain prompt never freezes the UI).
    static func auth() async -> Auth? { await Task.detached { resolveAuth() }.value }

    /// Cheap check for UI: is there a key or login? Never reads the secret, so it never prompts.
    static var isConfigured: Bool {
        authLock.lock(); let stored = cachedKey != nil || storedKey; authLock.unlock()
        if stored { return true }
        if let k = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !k.isEmpty { return true }
        return ["/opt/homebrew/bin/ant", "/usr/local/bin/ant", NSHomeDirectory() + "/.local/bin/ant"]
            .contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func setStored(_ v: Bool) { authLock.lock(); storedKey = v; authLock.unlock() }
    static func forgetCachedKey() { authLock.lock(); cachedKey = nil; authLock.unlock() }

    enum Keychain {
        static let service = "local.r5sync.anthropic"
        /// Attributes only (no secret), so macOS doesn't ask for permission.
        static func exists() -> Bool {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
            var item: CFTypeRef?
            return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess
        }
        static func read() -> String? {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
            var item: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let d = item as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }
        @discardableResult
        static func write(_ key: String?) -> Bool {
            let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
            SecItemDelete(base as CFDictionary)
            ClaudeClient.forgetCachedKey()
            guard let key, !key.isEmpty else { ClaudeClient.setStored(false); return true }
            var add = base; add[kSecValueData as String] = Data(key.utf8); add[kSecAttrAccount as String] = "api-key"
            let ok = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
            ClaudeClient.setStored(ok)
            return ok
        }
    }

    // MARK: Request

    struct ImagePart { let label: String; let jpeg: Data }

    /// The request body for a structured (JSON-schema) answer about some images.
    /// Prompt caching is on: the system prompt and any shared reference image are cached between calls.
    func structuredBody(system: String, images: [ImagePart], prompt: String, schema: [String: Any],
                        effort: String = "medium") -> [String: Any] {
        var content: [[String: Any]] = []
        for img in images {
            content.append(["type": "text", "text": img.label])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                        "data": img.jpeg.base64EncodedString()]])
        }
        content.append(["type": "text", "text": prompt])
        return [
            "model": effectiveModel,
            "max_tokens": 16000,
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": content]],
            "output_config": ["effort": effort, "format": ["type": "json_schema", "schema": schema]],
        ]
    }

    /// Sends images + instructions, returns the JSON object matching `schema`.
    func structured(system: String, images: [ImagePart], prompt: String, schema: [String: Any],
                    effort: String = "medium") async throws -> (json: [String: Any], usage: Usage) {
        let obj = try await post(structuredBody(system: system, images: images, prompt: prompt, schema: schema, effort: effort))
        return (try Self.structuredJSON(obj), Self.usage(obj))
    }

    static func structuredJSON(_ obj: [String: Any]) throws -> [String: Any] {
        if obj["stop_reason"] as? String == "refusal" { throw SyncError("Claude declined this request") }
        if obj["stop_reason"] as? String == "max_tokens" { throw SyncError("Claude's answer was cut off (max_tokens)") }
        let blocks = obj["content"] as? [[String: Any]] ?? []
        guard let text = blocks.last(where: { $0["type"] as? String == "text" })?["text"] as? String,
              let jd = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: jd)) as? [String: Any] else {
            throw SyncError("Claude returned no structured answer")
        }
        return json
    }

    static func usage(_ obj: [String: Any], batch: Bool = false) -> Usage {
        let u = obj["usage"] as? [String: Any] ?? [:]
        return Usage(inputTokens: u["input_tokens"] as? Int ?? 0, outputTokens: u["output_tokens"] as? Int ?? 0,
                     cacheRead: u["cache_read_input_tokens"] as? Int ?? 0,
                     cacheWrite: u["cache_creation_input_tokens"] as? Int ?? 0,
                     model: obj["model"] as? String, batch: batch)
    }

    private func authorize(_ req: inout URLRequest) {
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        switch auth {
        case .apiKey(let k): req.setValue(k, forHTTPHeaderField: "x-api-key")
        case .bearer(let t): req.setValue("Bearer \(t)", forHTTPHeaderField: "authorization")
        }
    }

    /// POST /v1/messages with retries; returns the decoded response. Adds server-side refusal fallback.
    /// Every response is recorded in the spend ledger; calls are refused once the monthly limit is reached.
    func post(_ requestBody: [String: Any]) async throws -> [String: Any] {
        try Spend.checkLimit()
        var requestBody = requestBody
        let m = requestBody["model"] as? String ?? effectiveModel
        if m != "claude-haiku-5-5" { requestBody["fallbacks"] = "default" }   // Haiku has no server-side fallback
        let data = try JSONSerialization.data(withJSONObject: requestBody)

        var attempt = 0
        while true {
            attempt += 1
            var req = URLRequest(url: Self.endpoint)
            req.httpMethod = "POST"
            req.timeoutInterval = 300
            req.httpBody = data
            authorize(&req)
            if requestBody["fallbacks"] != nil {
                req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            }
            let (respData, resp): (Data, URLResponse)
            do { (respData, resp) = try await URLSession.shared.data(for: req) } catch {
                if attempt < 4 { try await Task.sleep(nanoseconds: UInt64(attempt * 3) * 1_000_000_000); continue }
                throw SyncError("Can't reach the Claude API: \(error.localizedDescription)")
            }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] ?? [:]
            if status == 429 || status == 529 || status >= 500 {
                if attempt < 5 {
                    let retryAfter = Double((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after") ?? "") ?? Double(attempt * 5)
                    try await Task.sleep(nanoseconds: UInt64(min(retryAfter, 60) * 1_000_000_000))
                    continue
                }
            }
            guard status == 200 else {
                let msg = ((obj["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
                if status == 401 { throw SyncError("Claude API key was rejected (401). Update it in Settings.") }
                throw SyncError("Claude API error: \(msg)")
            }
            Spend.record(feature: feature, usd: Self.usd(Self.usage(obj)))
            if obj["stop_reason"] as? String == "refusal" {
                throw SyncError("Claude declined this request")
            }
            if obj["stop_reason"] as? String == "max_tokens" {
                throw SyncError("Claude's answer was cut off (max_tokens)")
            }
            return obj
        }
    }

    // MARK: Message Batches (half price; results within minutes to hours)

    private func send(_ method: String, _ url: URL, _ body: [String: Any]? = nil) async throws -> (Data, Int) {
        var attempt = 0
        while true {
            attempt += 1
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = 300
            authorize(&req)
            if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
            do {
                let (d, r) = try await URLSession.shared.data(for: req)
                let status = (r as? HTTPURLResponse)?.statusCode ?? 0
                if (status == 429 || status >= 500) && attempt < 5 { try await Task.sleep(nanoseconds: UInt64(attempt * 5) * 1_000_000_000); continue }
                if status == 401 { throw SyncError("Claude API key was rejected (401). Update it in Settings.") }
                return (d, status)
            } catch let e as SyncError { throw e } catch {
                if attempt < 5 { try await Task.sleep(nanoseconds: UInt64(attempt * 5) * 1_000_000_000); continue }
                throw SyncError("Can't reach the Claude API: \(error.localizedDescription)")
            }
        }
    }

    /// Submits requests as one batch, waits for it, and returns each message keyed by its id.
    /// `progress(done, total)` is called on each poll; `isCancelled` cancels the batch on the server.
    func batch(_ requests: [(id: String, body: [String: Any])],
               progress: @escaping @Sendable (Int, Int) async -> Void,
               isCancelled: @escaping @Sendable () async -> Bool) async throws -> [String: Result<[String: Any], SyncError>] {
        try Spend.checkLimit()
        let payload: [String: Any] = ["requests": requests.map { ["custom_id": $0.id, "params": $0.body] }]
        let (d, status) = try await send("POST", Self.batchEndpoint, payload)
        let created = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        guard status == 200, let id = created["id"] as? String else {
            let msg = ((created["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
            throw SyncError("Couldn't start the batch: \(msg)")
        }
        let statusURL = Self.batchEndpoint.appendingPathComponent(id)
        var info: [String: Any] = created
        while info["processing_status"] as? String != "ended" {
            if await isCancelled() {
                _ = try? await send("POST", statusURL.appendingPathComponent("cancel"))
                throw SyncError("Batch cancelled")
            }
            try await Task.sleep(nanoseconds: 20_000_000_000)
            let (d2, _) = try await send("GET", statusURL)
            info = (try? JSONSerialization.jsonObject(with: d2)) as? [String: Any] ?? info
            let c = info["request_counts"] as? [String: Int] ?? [:]
            let done = (c["succeeded"] ?? 0) + (c["errored"] ?? 0) + (c["canceled"] ?? 0) + (c["expired"] ?? 0)
            await progress(done, requests.count)
        }
        guard let resultsURL = (info["results_url"] as? String).flatMap(URL.init(string:)) else {
            throw SyncError("Batch finished without results")
        }
        let (rd, _) = try await send("GET", resultsURL)
        var out: [String: Result<[String: Any], SyncError>] = [:]
        var total = 0.0
        for line in String(decoding: rd, as: UTF8.self).split(separator: "\n") {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let cid = o["custom_id"] as? String, let r = o["result"] as? [String: Any] else { continue }
            if r["type"] as? String == "succeeded", let msg = r["message"] as? [String: Any] {
                total += Self.usd(Self.usage(msg, batch: true))
                out[cid] = .success(msg)
            } else {
                let err = ((r["error"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                out[cid] = .failure(SyncError(err ?? "Request \(r["type"] as? String ?? "failed")"))
            }
        }
        Spend.record(feature: feature, usd: total)
        return out
    }

    /// JPEG bytes of a cached preview, resized for the API (long edge ≤ maxPixel).
    static func jpeg(from url: URL, maxPixel: Int, quality: Double = 0.8) -> Data? {
        guard let img = ThumbnailCache.loadCG(url) else { return nil }
        let small = ThumbnailCache.resize(img, maxPixel: maxPixel)
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, small, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// Rough cost estimate in USD (selected model unless one is given).
    static func estimateUSD(images: Int, pixelsLongEdge: Int, outputTokensEach: Int = 600, model m: String? = nil,
                            batch: Bool = false) -> Double {
        // Image tokens ≈ (w × h) / 750; assume 3:2.
        let w = Double(pixelsLongEdge), h = w * 2 / 3
        let inTok = Double(images) * (w * h / 750 + 300)
        let outTok = Double(images) * Double(outputTokensEach)
        let p = prices(for: m ?? model)
        return (inTok / 1e6 * p.0 + outTok / 1e6 * p.1) * (batch ? 0.5 : 1)
    }
}

/// What Claude has cost, by month and feature, plus an optional monthly limit. Stored in the shared defaults,
/// so the app, the CLI and the API agree.
enum Spend {
    private static let lock = NSLock()
    private static let key = "spendLedger"

    static var monthKey: String { let f = DateFormatter(); f.dateFormat = "yyyy-MM"; return f.string(from: Date()) }

    /// month → feature → USD
    static var ledger: [String: [String: Double]] {
        lock.lock(); defer { lock.unlock() }
        return read()
    }
    private static func read() -> [String: [String: Double]] {
        guard let d = SyncEngine.defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: [String: Double]].self, from: d)) ?? [:]
    }

    static func record(feature: String, usd: Double) {
        guard usd > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        var l = read()
        l[monthKey, default: [:]][feature, default: 0] += usd
        SyncEngine.defaults.set(try? JSONEncoder().encode(l), forKey: key)
    }

    static var thisMonth: Double { ledger[monthKey]?.values.reduce(0, +) ?? 0 }

    /// Monthly limit in USD; 0 = none.
    static var monthlyLimit: Double {
        get { SyncEngine.defaults.double(forKey: "aiMonthlyLimit") }
        set { SyncEngine.defaults.set(max(0, newValue), forKey: "aiMonthlyLimit") }
    }

    static func checkLimit() throws {
        let cap = monthlyLimit
        if cap > 0, thisMonth >= cap {
            throw SyncError(String(format: "This month's AI limit of $%.2f is reached. Raise it in Settings → AI.", cap))
        }
    }

    static var json: [String: Any] {
        ["this_month_usd": (thisMonth * 10000).rounded() / 10000, "monthly_limit_usd": monthlyLimit,
         "by_month": ledger.mapValues { $0.mapValues { ($0 * 10000).rounded() / 10000 } }]
    }
}
