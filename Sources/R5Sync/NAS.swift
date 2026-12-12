import Foundation
import NetFS

/// A network share (e.g. a Synology "R5 Sync" shared folder) that we mirror the local library to.
struct NASTarget: Equatable {
    /// smb:// or afp:// share URL, e.g. smb://diskstation.local/R5%20Sync
    var shareURL: URL
    /// Optional folder inside the share ("" = share root).
    var subpath: String = ""

    var host: String { shareURL.host ?? "?" }
    var shareName: String {
        (shareURL.path.removingPercentEncoding ?? shareURL.path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    var label: String { "\(Self.firstLabel(host)) / \(shareName)\(subpath.isEmpty ? "" : "/" + subpath)" }

    /// "diskstation._afpovertcp._tcp.local" and "diskstation.local" both → "diskstation"
    static func firstLabel(_ host: String) -> String {
        String(host.split(separator: ".").first ?? Substring(host)).lowercased()
    }

    /// The local mount point of this share, if it's mounted (via SMB *or* AFP).
    func mountedRoot() -> URL? {
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
        for v in vols {
            guard let r = (try? v.resourceValues(forKeys: Set(keys)))?.volumeURLForRemounting else { continue }
            let other = NASTarget(shareURL: r)
            if Self.firstLabel(other.host) == Self.firstLabel(host),
               other.shareName.caseInsensitiveCompare(shareName) == .orderedSame {
                return v
            }
        }
        return nil
    }

    /// Folder we write into, mounting the share first if needed (uses Keychain credentials;
    /// may show the standard macOS login dialog).
    func resolveFolder(allowUI: Bool) async throws -> URL {
        let root: URL
        if let m = mountedRoot() {
            root = m
        } else {
            root = try await Task.detached { [shareURL] in
                var points: Unmanaged<CFArray>?
                let open = NSMutableDictionary()
                open["UIOption"] = allowUI ? "AllowUI" : "NoUI"   // kNAUIOptionKey / kNAUIOptionAllowUI
                let status = NetFSMountURLSync(shareURL as CFURL, nil, nil, nil, open, nil, &points)
                guard status == 0, let arr = points?.takeRetainedValue() as? [String], let p = arr.first else {
                    throw SyncError("Couldn't mount \(shareURL.absoluteString) (error \(status)). Connect to it once in Finder (⌘K) and save the password to Keychain.")
                }
                return URL(fileURLWithPath: p)
            }.value
        }
        let folder = subpath.isEmpty ? root : root.appendingPathComponent(subpath, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Builds a target from a folder the user picked inside a mounted share.
    static func from(pickedFolder url: URL) -> NASTarget? {
        guard let vals = try? url.resourceValues(forKeys: [.volumeURLForRemountingKey, .volumeURLKey]),
              var share = vals.volumeURLForRemounting, let volRoot = vals.volume else { return nil }
        // Prefer SMB for (re)mounting: AFP is deprecated on macOS.
        if share.scheme == "afp", var c = URLComponents(url: share, resolvingAgainstBaseURL: false) {
            c.scheme = "smb"
            c.user = nil
            c.host = firstLabel(c.host ?? "") + ".local"
            share = c.url ?? share
        } else if var c = URLComponents(url: share, resolvingAgainstBaseURL: false) {
            c.user = nil; c.password = nil
            share = c.url ?? share
        }
        let rel = url.standardizedFileURL.path.dropFirst(volRoot.standardizedFileURL.path.count)
        return NASTarget(shareURL: share, subpath: rel.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
}

struct MirrorResult {
    var copied = 0
    var skipped = 0
    var failed = 0
    var failedFiles: [String] = []
    var bytes: Int64 = 0
    var error: String?

    var json: [String: Any] {
        ["copied": copied, "already_there": skipped, "failed": failed, "failed_files": failedFiles,
         "bytes": bytes, "error": error ?? NSNull(), "ok": error == nil && failed == 0]
    }
}
