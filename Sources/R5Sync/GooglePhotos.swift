import Foundation
import Network
import CryptoKit
import AppKit
import Security

/// Uploads photos to Google Photos albums with the Google Photos Library API.
///
/// Google only lets apps *add* to Google Photos and manage albums the app created (it can't read your library),
/// which is all R5 Sync needs. Setup is one-time: create an OAuth client of type "Desktop app" in Google Cloud
/// (Photos Library API enabled), paste its client ID and secret in Settings, and sign in. The refresh token is
/// kept in your Keychain.
@MainActor
final class GooglePhotos: ObservableObject {
    static let shared = GooglePhotos()
    static let scope = "https://www.googleapis.com/auth/photoslibrary.appendonly"

    @Published private(set) var signedIn = false

    private init() {
        Task.detached { let has = Keychain.exists(); await MainActor.run { GooglePhotos.shared.signedIn = has } }
    }
    @Published private(set) var status = ""

    var clientID: String {
        get { SyncEngine.defaults.string(forKey: "googleClientID") ?? "" }
        set { SyncEngine.defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "googleClientID") }
    }
    /// For "Desktop app" OAuth clients Google issues a secret that isn't confidential; it's stored with the ID.
    var clientSecret: String {
        get { SyncEngine.defaults.string(forKey: "googleClientSecret") ?? "" }
        set { SyncEngine.defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "googleClientSecret") }
    }
    var isConfigured: Bool { !clientID.isEmpty }

    /// Album IDs this app created, by title (Google won't let the app list other albums).
    /// Album web addresses (photos.google.com/lr/album/…), by title. Open one and tap Share to get a link:
    /// since March 2025 Google no longer lets apps share albums themselves.
    var albumURLs: [String: String] {
        get { (SyncEngine.defaults.dictionary(forKey: "googleAlbumURLs") as? [String: String]) ?? [:] }
        set { SyncEngine.defaults.set(newValue, forKey: "googleAlbumURLs") }
    }
    private var albumIDs: [String: String] {
        get { (SyncEngine.defaults.dictionary(forKey: "googleAlbums") as? [String: String]) ?? [:] }
        set { SyncEngine.defaults.set(newValue, forKey: "googleAlbums") }
    }

    // MARK: Sign in (OAuth 2.0 for desktop apps: loopback redirect + PKCE)

    private var listener: NWListener?

    /// A sign-in in progress: the consent URL, and what's needed to finish it from a pasted redirect URL.
    private(set) var pendingURL: URL?
    private var pending: (verifier: String, redirect: String, state: String)?

    func signIn() async throws {
        let url = try await beginSignIn()
        NSWorkspace.shared.open(url)
        try await waitForSignIn()
    }

    private var loopbackTask: Task<String, Error>?

    /// Starts a sign-in and returns Google's consent URL (open it on this Mac, or anywhere and paste the
    /// final 127.0.0.1 address back with `complete(redirectURL:)`).
    func beginSignIn() async throws -> URL {
        guard isConfigured else { throw SyncError("Add a Google OAuth client ID in Settings first") }
        listener?.cancel(); listener = nil
        let verifier = Self.randomURLSafe(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)
        let (port, codeTask) = try await startLoopback(expectState: state)
        let redirect = "http://127.0.0.1:\(port)"
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: clientID), .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"), .init(name: "scope", value: Self.scope),
            .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"), .init(name: "prompt", value: "consent"),
            .init(name: "state", value: state),
        ]
        status = "Waiting for you to sign in in your browser…"
        pending = (verifier, redirect, state)
        pendingURL = c.url!
        loopbackTask = codeTask
        Task { [weak self] in   // finishes by itself when the browser on this Mac reaches the loopback
            if let code = try? await codeTask.value, let self, self.pending?.state == state { try? await self.exchange(code: code) }
        }
        return c.url!
    }

    /// Waits until the sign-in started by `beginSignIn` is finished (either way).
    func waitForSignIn(timeout: TimeInterval = 300) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if pending == nil { if signedIn { return } else { throw SyncError(status.isEmpty ? "Sign-in failed" : status) } }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw SyncError("Timed out waiting for Google sign-in")
    }

    /// Finish a sign-in from the address the browser ended on (http://127.0.0.1:PORT/?state=…&code=…),
    /// for when consent happened on another device.
    func complete(redirectURL: String) async throws {
        guard let p = pending else { throw SyncError("No Google sign-in in progress: start one first") }
        let items = URLComponents(string: redirectURL.trimmingCharacters(in: .whitespacesAndNewlines))?.queryItems ?? []
        if let e = items.first(where: { $0.name == "error" })?.value { pending = nil; status = "Sign-in failed: \(e)"; throw SyncError(status) }
        guard let code = items.first(where: { $0.name == "code" })?.value else { throw SyncError("That address has no ?code=…") }
        guard items.first(where: { $0.name == "state" })?.value == p.state else { throw SyncError("That address is from a different sign-in attempt") }
        try await exchange(code: code)
    }

    private func exchange(code: String) async throws {
        guard let p = pending else { return }
        pending = nil; pendingURL = nil
        listener?.cancel(); listener = nil
        let verifier = p.verifier, redirect = p.redirect
        let tok: [String: Any]
        do {
            tok = try await tokenRequest([
            "client_id": clientID, "client_secret": clientSecret, "code": code, "code_verifier": verifier,
            "grant_type": "authorization_code", "redirect_uri": redirect,
        ])
        } catch { status = "Sign-in failed: \(error.localizedDescription)"; throw error }
        guard let refresh = tok["refresh_token"] as? String else { status = "Google didn't return a refresh token"; throw SyncError(status) }
        _ = Keychain.write(refresh)
        accessToken = tok["access_token"] as? String
        accessExpiry = Date().addingTimeInterval((tok["expires_in"] as? Double ?? 3600) - 60)
        signedIn = true
        status = "Signed in to Google Photos"
    }

    func signOut() { _ = Keychain.write(nil); signedIn = false; accessToken = nil; status = "Signed out" }

    /// One-shot HTTP listener on 127.0.0.1 that receives Google's redirect with ?code=…
    private func startLoopback(expectState: String) async throws -> (UInt16, Task<String, Error>) {
        let l = try NWListener(using: .tcp, on: .any)
        listener = l
        let box = CodeBox()
        l.newConnectionHandler = { conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let req = String(decoding: data ?? Data(), as: UTF8.self)
                let target = req.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let items = URLComponents(string: "http://x" + target)?.queryItems ?? []
                let code = items.first { $0.name == "code" }?.value
                let ok = code != nil && items.first { $0.name == "state" }?.value == expectState
                let page = ok ? "Signed in. You can close this tab and go back to R5 Sync."
                              : "Sign-in failed: \(items.first { $0.name == "error" }?.value ?? "no code"). Close this tab and try again."
                let html = "<html><body style='font:16px -apple-system;margin:40px'>\(page)</body></html>"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                Task { await box.finish(ok ? .success(code!) : .failure(SyncError("Google sign-in was cancelled or failed"))) }
            }
        }
        let ready = CodeBox()
        l.stateUpdateHandler = { st in
            if case .ready = st { Task { await ready.finish(.success(String(l.port?.rawValue ?? 0))) } }
            if case .failed(let e) = st { Task { await ready.finish(.failure(e)) } }
        }
        l.start(queue: .main)
        let portString = try await ready.wait()
        let task = Task<String, Error> {
            defer { Task { @MainActor in self.listener?.cancel(); self.listener = nil } }
            return try await box.wait(timeout: 300)
        }
        return (UInt16(portString) ?? 0, task)
    }

    // MARK: Tokens

    private var accessToken: String?
    private var accessExpiry = Date.distantPast

    private func token() async throws -> String {
        if let t = accessToken, Date() < accessExpiry { return t }
        let refresh: String? = await Task.detached { Keychain.read() }.value
        guard let refresh else { signedIn = false; throw SyncError("Sign in to Google Photos in Settings first") }
        let tok = try await tokenRequest(["client_id": clientID, "client_secret": clientSecret,
                                          "refresh_token": refresh, "grant_type": "refresh_token"])
        guard let t = tok["access_token"] as? String else { throw SyncError("Google refused the saved sign-in; sign in again") }
        accessToken = t
        accessExpiry = Date().addingTimeInterval((tok["expires_in"] as? Double ?? 3600) - 60)
        return t
    }

    private func tokenRequest(_ form: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        var c = URLComponents(); c.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (d, r) = try await URLSession.shared.data(for: req)
        let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        guard (r as? HTTPURLResponse)?.statusCode == 200 else {
            throw SyncError("Google sign-in error: \(o["error_description"] as? String ?? o["error"] as? String ?? "HTTP \((r as? HTTPURLResponse)?.statusCode ?? 0)")")
        }
        return o
    }

    // MARK: Upload

    private func api(_ path: String, json: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://photoslibrary.googleapis.com/v1/" + path)!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(try await token())", forHTTPHeaderField: "authorization")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (d, r) = try await URLSession.shared.data(for: req)
        let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        guard (r as? HTTPURLResponse)?.statusCode == 200 else {
            let msg = (o["error"] as? [String: Any])?["message"] as? String ?? "HTTP \((r as? HTTPURLResponse)?.statusCode ?? 0)"
            throw SyncError("Google Photos: \(msg)")
        }
        return o
    }

    private func albumID(_ title: String) async throws -> String {
        if let id = albumIDs[title] { return id }
        let o = try await api("albums", json: ["album": ["title": title]])
        guard let id = o["id"] as? String else { throw SyncError("Google Photos didn't create the album") }
        albumIDs[title] = id
        if let u = o["productUrl"] as? String { var m = albumURLs; m[title] = u; albumURLs = m }
        return id
    }

    private func uploadBytes(_ file: URL, mime: String) async throws -> String {
        var req = URLRequest(url: URL(string: "https://photoslibrary.googleapis.com/v1/uploads")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("Bearer \(try await token())", forHTTPHeaderField: "authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        req.setValue(mime, forHTTPHeaderField: "X-Goog-Upload-Content-Type")
        req.setValue("raw", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        let (d, r) = try await URLSession.shared.upload(for: req, fromFile: file)
        guard (r as? HTTPURLResponse)?.statusCode == 200, let token = String(data: d, encoding: .utf8), !token.isEmpty else {
            throw SyncError("Upload of \(file.lastPathComponent) failed (HTTP \((r as? HTTPURLResponse)?.statusCode ?? 0))")
        }
        return token
    }

    /// Uploads files (JPEG/HEIC/video; RAWs are sent as a full-size JPEG) into an album, 50 at a time.
    /// `progress(done, total)` reports each upload. Returns how many were added.
    func upload(_ files: [(url: URL, description: String?)], album: String,
                progress: @escaping (Int, Int) -> Void) async throws -> Int {
        let id = try await albumID(album)
        var added = 0
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("r5sync-gphotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        for chunk in stride(from: 0, to: files.count, by: 50).map({ Array(files[$0..<min($0 + 50, files.count)]) }) {
            var items: [[String: Any]] = []
            for f in chunk {
                var src = f.url
                var mime = Self.mime(src)
                if Develop.isRAW(src) {
                    let jpg = tmp.appendingPathComponent(src.deletingPathExtension().lastPathComponent + ".jpg")
                    let s = src
                    try await Task.detached { try Develop.write(Develop.embeddedPreview(s, maxPixel: nil), to: jpg, format: .jpeg, quality: 0.92, metadataFrom: s) }.value
                    src = jpg; mime = "image/jpeg"
                }
                let token = try await uploadBytes(src, mime: mime)
                var item: [String: Any] = ["simpleMediaItem": ["uploadToken": token, "fileName": src.lastPathComponent]]
                if let d = f.description, !d.isEmpty { item["description"] = String(d.prefix(1000)) }
                items.append(item)
                progress(added + items.count, files.count)
            }
            let o = try await api("mediaItems:batchCreate", json: ["albumId": id, "newMediaItems": items])
            added += (o["newMediaItemResults"] as? [[String: Any]] ?? []).filter {
                (($0["status"] as? [String: Any])?["message"] as? String ?? "") .lowercased().contains("success")
                    || $0["mediaItem"] != nil
            }.count
        }
        return added
    }

    static func mime(_ u: URL) -> String {
        switch u.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "heic": return "image/heic"
        case "png": return "image/png"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        default: return "application/octet-stream"
        }
    }

    static func randomURLSafe(_ n: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
        return Data(bytes).base64URL
    }

    enum Keychain {
        static let service = "local.r5sync.google"
        static func exists() -> Bool {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true]
            var r: CFTypeRef?
            return SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess
        }
        static func read() -> String? {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnData as String: true]
            var r: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess, let d = r as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }
        static func write(_ v: String?) -> Bool {
            let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
            SecItemDelete(base as CFDictionary)
            guard let v else { return true }
            var add = base; add[kSecValueData as String] = Data(v.utf8); add[kSecAttrAccount as String] = "refresh-token"
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
    }
}

/// Waits for one value delivered from a callback.
actor CodeBox {
    private var result: Result<String, Error>?
    private var waiters: [CheckedContinuation<String, Error>] = []
    func finish(_ r: Result<String, Error>) {
        guard result == nil else { return }
        result = r
        for w in waiters { w.resume(with: r) }
        waiters = []
    }
    func wait(timeout: TimeInterval = 60) async throws -> String {
        if let r = result { return try r.get() }
        Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); finish(.failure(SyncError("Timed out waiting for Google sign-in"))) }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
