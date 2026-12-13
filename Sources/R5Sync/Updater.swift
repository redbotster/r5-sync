import Foundation
import AppKit

/// Checks GitHub for a newer release (once a day, or on demand). Never installs anything by itself:
/// it shows what's new and opens the download.
@MainActor final class Updater: ObservableObject {
    static let shared = Updater()
    static let repo = "redbotster/r5-sync"
    @Published private(set) var latest: (version: String, notes: String, page: URL, download: URL?)?
    @Published private(set) var checking = false
    @Published private(set) var lastError: String?

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
    var updateAvailable: Bool { latest.map { Self.isNewer($0.version, than: Self.currentVersion) } ?? false }

    var autoCheck: Bool {
        get { SyncEngine.defaults.object(forKey: "updateAutoCheck") as? Bool ?? true }
        set { SyncEngine.defaults.set(newValue, forKey: "updateAutoCheck"); objectWillChange.send() }
    }

    func checkIfDue() {
        guard autoCheck else { return }
        let last = SyncEngine.defaults.double(forKey: "updateLastCheck")
        if Date().timeIntervalSince1970 - last > 86400 { Task { await check() } }
    }

    @discardableResult
    func check() async -> Bool {
        checking = true; lastError = nil
        defer { checking = false }
        SyncEngine.defaults.set(Date().timeIntervalSince1970, forKey: "updateLastCheck")
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("R5Sync-update-check", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = o["tag_name"] as? String, let page = (o["html_url"] as? String).flatMap(URL.init(string:)) else {
                lastError = "No release found"; return false
            }
            let zip = (o["assets"] as? [[String: Any]] ?? []).first { ($0["name"] as? String)?.hasSuffix(".zip") == true }
            latest = (tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")), o["body"] as? String ?? "", page,
                      (zip?["browser_download_url"] as? String).flatMap(URL.init(string:)))
            return updateAvailable
        } catch { lastError = error.localizedDescription; return false }
    }

    func openDownload() {
        guard let l = latest else { return }
        NSWorkspace.shared.open(l.download ?? l.page)
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }, pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    var json: [String: Any] {
        ["current": Self.currentVersion, "latest": latest?.version ?? NSNull(), "update_available": updateAvailable,
         "page": latest?.page.absoluteString ?? NSNull(), "download": latest?.download?.absoluteString ?? NSNull(),
         "auto_check": autoCheck, "error": lastError ?? NSNull()]
    }
}
