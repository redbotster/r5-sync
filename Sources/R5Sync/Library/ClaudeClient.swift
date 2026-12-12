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
    /// $ per million tokens (input, output) for cost display.
    static var prices: (Double, Double) {
        switch model {
        case "claude-sonnet-5-5": return (2, 10)
        case "claude-haiku-5-5": return (0.10, 0.50)
        default: return (4, 20)
        }
    }
    static func usd(_ u: Usage) -> Double { Double(u.inputTokens) / 1e6 * prices.0 + Double(u.outputTokens) / 1e6 * prices.1 }
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let apiVersion = "2026-10-21"

    enum Auth { case apiKey(String), bearer(String) }

    struct Usage { var inputTokens = 0; var outputTokens = 0 }

    let auth: Auth

    // MARK: Credentials

    /// Keychain → ANTHROPIC_API_KEY → `ant auth login` profile (if the `ant` CLI is installed).
    static func resolveAuth() -> Auth? {
        if let k = Keychain.read(), !k.isEmpty { return .apiKey(k) }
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

    static var isConfigured: Bool { resolveAuth() != nil }

    enum Keychain {
        static let service = "local.r5sync.anthropic"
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
            guard let key, !key.isEmpty else { return true }
            var add = base; add[kSecValueData as String] = Data(key.utf8); add[kSecAttrAccount as String] = "api-key"
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
    }

    // MARK: Request

    struct ImagePart { let label: String; let jpeg: Data }

    /// Sends images + instructions, returns the JSON object matching `schema`.
    func structured(system: String, images: [ImagePart], prompt: String, schema: [String: Any],
                    effort: String = "medium") async throws -> (json: [String: Any], usage: Usage) {
        var content: [[String: Any]] = []
        for img in images {
            content.append(["type": "text", "text": img.label])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                        "data": img.jpeg.base64EncodedString()]])
        }
        content.append(["type": "text", "text": prompt])
        let body: [String: Any] = [
            "model": Self.model,
            "max_tokens": 16000,
            "system": system,
            "messages": [["role": "user", "content": content]],
            "output_config": ["effort": effort, "format": ["type": "json_schema", "schema": schema]],
        ]
        let obj = try await post(body)
        let blocks = obj["content"] as? [[String: Any]] ?? []
        guard let text = blocks.last(where: { $0["type"] as? String == "text" })?["text"] as? String,
              let jd = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: jd)) as? [String: Any] else {
            throw SyncError("Claude returned no structured answer")
        }
        return (json, Self.usage(obj))
    }

    static func usage(_ obj: [String: Any]) -> Usage {
        let u = obj["usage"] as? [String: Any] ?? [:]
        return Usage(inputTokens: (u["input_tokens"] as? Int ?? 0) + (u["cache_read_input_tokens"] as? Int ?? 0)
                     + (u["cache_creation_input_tokens"] as? Int ?? 0),
                     outputTokens: u["output_tokens"] as? Int ?? 0)
    }

    /// POST /v1/messages with retries; returns the decoded response. Adds server-side refusal fallback.
    func post(_ requestBody: [String: Any]) async throws -> [String: Any] {
        var requestBody = requestBody
        if Self.model != "claude-haiku-5-5" { requestBody["fallbacks"] = "default" }   // Haiku has no server-side fallback
        let data = try JSONSerialization.data(withJSONObject: requestBody)

        var attempt = 0
        while true {
            attempt += 1
            var req = URLRequest(url: Self.endpoint)
            req.httpMethod = "POST"
            req.timeoutInterval = 300
            req.httpBody = data
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
            if requestBody["fallbacks"] != nil {
                req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            }
            switch auth {
            case .apiKey(let k): req.setValue(k, forHTTPHeaderField: "x-api-key")
            case .bearer(let t): req.setValue("Bearer \(t)", forHTTPHeaderField: "authorization")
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
            if obj["stop_reason"] as? String == "refusal" {
                throw SyncError("Claude declined this request")
            }
            if obj["stop_reason"] as? String == "max_tokens" {
                throw SyncError("Claude's answer was cut off (max_tokens)")
            }
            return obj
        }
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

    /// Rough cost estimate in USD for the selected model.
    static func estimateUSD(images: Int, pixelsLongEdge: Int, outputTokensEach: Int = 600) -> Double {
        // Image tokens ≈ (w × h) / 750; assume 3:2.
        let w = Double(pixelsLongEdge), h = w * 2 / 3
        let inTok = Double(images) * (w * h / 750 + 300)
        let outTok = Double(images) * Double(outputTokensEach)
        return inTok / 1e6 * prices.0 + outTok / 1e6 * prices.1
    }
}
