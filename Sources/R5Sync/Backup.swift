import Foundation
import CryptoKit

// MARK: - Checksums

/// SHA-256 of every imported file, kept in <library>/.r5sync/checksums.json ("2026-12-12/4P0A6014.CR3": "ab12…").
/// Written as files arrive, used to verify backups and to catch silent corruption later (`r5sync verify`).
final class ChecksumStore: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var map: [String: String]
    private var dirty = 0

    init(root: URL) {
        url = root.appendingPathComponent(".r5sync/checksums.json")
        map = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    subscript(rel: String) -> String? { lock.lock(); defer { lock.unlock() }; return map[rel] }
    var count: Int { lock.lock(); defer { lock.unlock() }; return map.count }

    func set(_ rel: String, _ hash: String) {
        lock.lock(); map[rel] = hash; dirty += 1; let flush = dirty >= 25; lock.unlock()
        if flush { save() }
    }

    func save() {
        lock.lock(); let snapshot = map; dirty = 0; lock.unlock()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }

    /// Streaming SHA-256 (8 MB chunks), hex.
    static func sha256(_ file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Extra backup folders

/// A folder to copy the library into after each sync, e.g. the Google Drive for desktop folder,
/// Amazon Photos' watched folder, iCloud Drive, or an external disk.
struct ExtraBackup: Codable, Identifiable, Equatable {
    enum Mode: String, Codable, CaseIterable { case everything, jpegs }
    var path: String
    var mode: Mode = .everything      // jpegs = only Edits/ and Exports/ (what you'd share), not RAWs
    var enabled = true
    var id: String { path }
    var label: String {
        let p = (path as NSString).abbreviatingWithTildeInPath
        if path.contains("GoogleDrive") || path.contains("Google Drive") { return "Google Drive · " + p }
        if path.contains("Mobile Documents") { return "iCloud Drive · " + p }
        if path.contains("Amazon") { return "Amazon Photos · " + p }
        return p
    }
    func includes(_ rel: String) -> Bool {
        mode == .everything || rel.contains("/Edits/") || rel.contains("/Exports/")
    }

    /// Folders that look like cloud-sync roots on this Mac, to offer in the UI.
    static func suggestions() -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        let cloud = NSHomeDirectory() + "/Library/CloudStorage"
        for d in (try? fm.contentsOfDirectory(atPath: cloud)) ?? [] where d.hasPrefix("GoogleDrive") || d.hasPrefix("OneDrive") || d.hasPrefix("Dropbox") {
            let my = cloud + "/" + d + "/My Drive"
            out.append(fm.fileExists(atPath: my) ? my + "/R5 Sync" : cloud + "/" + d + "/R5 Sync")
        }
        let icloud = NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs"
        if fm.fileExists(atPath: icloud) { out.append(icloud + "/R5 Sync") }
        return out
    }
}

// MARK: - Safe to format

/// Whether every file on a card is already copied somewhere safe (matched by name and size).
struct SafeStatus: Equatable {
    var total = 0
    var onMac = 0
    var onNAS = 0
    var onBoth = 0
    var missing: [String] = []        // on neither (first few)
    var missingCount = 0
    var empty = 0                     // 0-byte files on the card (never written by the camera)
    var nasChecked = false
    var checkedAt = Date()

    /// Every file has at least one verified copy (Mac or NAS). The headline says how many have only one.
    var safe: Bool { total > 0 && missingCount == 0 }
    var headline: String {
        if total == 0 { return "No files" }
        if missingCount > 0 { return "Not safe to format: \(missingCount) file\(missingCount == 1 ? "" : "s") not copied yet" }
        let note = empty > 0 ? " (\(empty) empty file\(empty == 1 ? "" : "s") on the card skipped)" : ""
        if nasChecked {
            if onBoth == total { return "Safe to format: all \(total) files are on your Mac and the NAS" + note }
            let nasOnly = onNAS - onBoth, macOnly = onMac - onBoth
            var parts: [String] = []
            if onBoth > 0 { parts.append("\(onBoth) on Mac + NAS") }
            if nasOnly > 0 { parts.append("\(nasOnly) on the NAS only") }
            if macOnly > 0 { parts.append("\(macOnly) on the Mac only") }
            return "Safe to format: all \(total) files are copied — " + parts.joined(separator: ", ") + note
        }
        return "Safe to format: all \(total) files are on your Mac (one copy; add a NAS backup for two)" + note
    }
    var json: [String: Any] {
        ["safe_to_format": safe, "total": total, "on_mac": onMac, "on_nas": onNAS, "on_both": onBoth,
         "missing": missingCount, "missing_examples": missing, "empty_on_card": empty, "nas_checked": nasChecked, "summary": headline]
    }
}


extension ChecksumStore {
    nonisolated(unsafe) private static var computed: [String: String] = [:]
    private static let computedLock = NSLock()

    /// A hash computed while a file was copied, so it needn't be read back (keyed by the copy's path).
    static func remember(_ hash: String, for url: URL) {
        computedLock.lock(); computed[url.standardizedFileURL.path] = hash; computedLock.unlock()
    }
    static func take(for url: URL) -> String? {
        computedLock.lock(); defer { computedLock.unlock() }
        return computed.removeValue(forKey: url.standardizedFileURL.path)
    }

    /// Copies `src` to `dst` in 8 MB chunks, reading the next chunk while the previous one is written (so a slow
    /// card and a network share work at the same time), and returns the SHA-256 of the bytes written.
    static func copyAndHash(from src: URL, to dst: URL) throws -> String {
        guard FileManager.default.createFile(atPath: dst.path, contents: nil) else { throw SyncError("Can't create \(dst.lastPathComponent)") }
        let input = try FileHandle(forReadingFrom: src)
        let output = try FileHandle(forWritingTo: dst)
        defer { try? input.close(); try? output.close() }
        let chunk = 8 << 20
        // At most 2 chunks in flight. (Created at 0 and signalled: libdispatch traps if a semaphore is freed
        // below its initial value.)
        let slots = DispatchSemaphore(value: 0)
        slots.signal(); slots.signal()
        let lock = NSLock()
        var queue: [Data] = []
        var readError: Error?
        var finished = false
        let available = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while true {
                slots.wait()
                do {
                    let d = try input.read(upToCount: chunk) ?? Data()
                    lock.lock(); if d.isEmpty { finished = true } else { queue.append(d) }; lock.unlock()
                    available.signal()
                    if d.isEmpty { return }
                } catch {
                    lock.lock(); readError = error; finished = true; lock.unlock()
                    available.signal(); return
                }
            }
        }
        var hasher = SHA256()
        while true {
            available.wait()
            lock.lock()
            let next = queue.isEmpty ? nil : queue.removeFirst()
            let done = finished && queue.isEmpty && next == nil
            let e = readError
            lock.unlock()
            if let e { throw e }
            if let next {
                hasher.update(data: next)
                try output.write(contentsOf: next)
                slots.signal()
            }
            if done { break }
        }
        try output.synchronize()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
