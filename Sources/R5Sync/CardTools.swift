import Foundation

// MARK: - Problem files

/// A file on a card that needs attention.
struct CardIssue: Identifiable, Equatable {
    enum Kind: String { case empty, failed }
    let name: String
    let sourceID: String
    let kind: Kind
    let detail: String
    var id: String { sourceID + "|" + name + "|" + kind.rawValue }
    var json: [String: Any] { ["name": name, "source": sourceID, "kind": kind.rawValue, "detail": detail] }
}

// MARK: - Byte-for-byte check

/// Result of re-reading every copy of a card's files and comparing SHA-256 with the card (or with the fingerprint
/// taken while the file streamed off the card).
struct DeepCheck: Equatable {
    var total = 0
    var checked = 0
    var matched = 0
    var mismatched: [String] = []
    var missing: [String] = []
    var unreadable: [String] = []
    var empty = 0
    var finished = false
    var cancelled = false
    var at = Date()
    var fileCount = 0              // card listing size when checked; a changed card invalidates the check

    var clean: Bool { finished && !cancelled && total > 0 && matched == total && mismatched.isEmpty && missing.isEmpty && unreadable.isEmpty }
    var headline: String {
        if !finished { return cancelled ? "Check cancelled at \(checked) of \(total)" : "Checking \(checked) of \(total)…" }
        if clean { return "Verified: all \(total) files match byte-for-byte" + (empty > 0 ? " (\(empty) empty on the card)" : "") }
        var parts: [String] = []
        if !mismatched.isEmpty { parts.append("\(mismatched.count) differ") }
        if !missing.isEmpty { parts.append("\(missing.count) missing") }
        if !unreadable.isEmpty { parts.append("\(unreadable.count) unreadable") }
        return "Not verified: " + parts.joined(separator: ", ")
    }
    var json: [String: Any] {
        ["total": total, "checked": checked, "matched": matched, "mismatched": mismatched, "missing": missing,
         "unreadable": unreadable, "empty_on_card": empty, "finished": finished, "clean": clean,
         "summary": headline, "at": ISO8601DateFormatter().string(from: at)]
    }
}

extension SyncEngine {
    /// Roots that may hold copies: the library, and the NAS folder if it's connected.
    func copyRoots() async -> [(label: String, root: URL)] {
        var out = [("Mac", destination.standardizedFileURL)]
        if let t = nasTarget, let d = try? await t.resolveFolder(allowUI: false) { out.append(("NAS", d.standardizedFileURL)) }
        return out
    }

    /// Where a card file's copy lives under `root` (date folder + name, or "name (2)" when Canon's counter rolled over).
    nonisolated static func findCopy(of f: RemoteFile, in root: URL, byDate: Bool) -> (url: URL, rel: String)? {
        let fm = FileManager.default
        let day = byDate ? (f.date.map { SyncEngine.dayFormat.string(from: $0) } ?? "Undated") + "/" : ""
        let base = (f.name as NSString).deletingPathExtension, ext = (f.name as NSString).pathExtension
        for n in 1...5 {
            let name = n == 1 ? f.name : "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            let u = root.appendingPathComponent(day + name)
            guard let a = try? fm.attributesOfItem(atPath: u.path) else { return nil }
            if (a[.size] as? NSNumber)?.int64Value == f.size { return (u, day + name) }
        }
        return nil
    }

    /// Reads every copy (Mac and NAS) of every file on the card and compares SHA-256. Uses the fingerprint recorded
    /// while the file streamed off the card when there is one, so the card itself is only re-read for older imports.
    @discardableResult
    func deepCheck(sourceID: String) async -> DeepCheck {
        guard !syncing else { return DeepCheck() }
        guard let files = listings[sourceID] else { return DeepCheck() }
        syncing = true; syncRunID += 1; cancelRequested = false
        defer { syncing = false }
        let roots = await copyRoots()
        let stores = roots.map { checksums(for: $0.root) }
        let byDate = organizeByDate
        var seen = Set<String>()
        let unique = files.filter { seen.insert("\($0.name)|\($0.size)").inserted }
        var dc = DeepCheck(fileCount: files.count)
        dc.empty = unique.filter { $0.size == 0 }.count
        let work = unique.filter { $0.size > 0 }
        dc.total = work.count
        deepChecks[sourceID] = dc
        // Find every copy up front (cheap stats) so progress and ETA count only bytes that will really be read.
        let located: [[(Int, URL, String)]] = await Task.detached {
            work.map { f in roots.enumerated().compactMap { (k, r) in Self.findCopy(of: f, in: r.root, byDate: byDate).map { (k, $0.url, $0.rel) } } }
        }.value
        progress = SyncProgress(phase: "Checking copies", total: work.count,
                                bytesTotal: zip(work, located).reduce(Int64(0)) { $0 + $1.0.size * Int64($1.1.count) })
        info("Check: reading \(work.count) file(s) on \(roots.map(\.label).joined(separator: " + ")) and comparing SHA-256…")
        for (i, f) in work.enumerated() {
            if cancelRequested { dc.cancelled = true; break }
            progress.index = i + 1; progress.currentName = f.name
            let copies = located[i]
            if copies.isEmpty { dc.missing.append(f.name); dc.checked += 1; deepChecks[sourceID] = dc; continue }
            var expected = copies.compactMap { stores[$0.0][$0.2] }.first
            let cardURL = f.localURL
            let hashes: [String?] = await Task.detached(priority: .userInitiated) {
                await withTaskGroup(of: (Int, String?).self) { g in
                    for (j, c) in copies.enumerated() { g.addTask { (j, try? ChecksumStore.sha256(c.1)) } }
                    var out = [String?](repeating: nil, count: copies.count)
                    for await (j, h) in g { out[j] = h }
                    return out
                }
            }.value
            if expected == nil, let cardURL {
                expected = await Task.detached { try? ChecksumStore.sha256(cardURL) }.value
            }
            progress.bytesDone += f.size * Int64(copies.count)
            if hashes.contains(where: { $0 == nil }) { dc.unreadable.append(f.name) }
            else if let expected {
                if hashes.allSatisfy({ $0 == expected }) { dc.matched += 1 }
                else { dc.mismatched.append(f.name); err("Check: a copy of \(f.name) differs from the card") }
                for (j, c) in copies.enumerated() where stores[c.0][c.2] == nil && hashes[j] == expected { stores[c.0].set(c.2, expected) }
            } else if Set(hashes.compactMap { $0 }).count == 1 {
                dc.matched += 1   // camera source with no fingerprint: copies agree with each other
            } else { dc.mismatched.append(f.name) }
            dc.checked += 1
            if i % 10 == 0 { deepChecks[sourceID] = dc }
        }
        stores.forEach { $0.save() }
        dc.finished = !dc.cancelled
        dc.at = Date()
        deepChecks[sourceID] = dc
        if dc.clean { ok("Check: " + dc.headline) } else { warn("Check: " + dc.headline) }
        return dc
    }

    // MARK: - Retry

    /// Copies only the files that failed last time.
    @discardableResult
    func retryFailed() async -> SyncResult {
        let names = Set(issues.filter { $0.kind == .failed }.map(\.name))
        guard !names.isEmpty else { return SyncResult() }
        info("Retrying \(names.count) failed file(s)…")
        retryOnly = names
        defer { retryOnly = nil }
        if let job = pendingDirect { return await syncDirect(job) }
        return await syncNow(range: DateRange())
    }

    // MARK: - Format card

    /// Why the card can't be erased yet, or nil when it can.
    func formatBlocker(sourceID: String) -> String? {
        guard let src = sources.first(where: { $0.id == sourceID }) else { return "That card isn't connected" }
        guard src.kind == .card else { return "Format a card in the camera (Menu › Format card); this only works in a card reader" }
        guard !syncing else { return "Wait for the current job to finish" }
        guard let dc = deepChecks[sourceID], dc.finished else { return "Run “Check copies” first, so every file is proven to be copied" }
        guard dc.clean else { return dc.headline }
        guard Date().timeIntervalSince(dc.at) < 6 * 3600 else { return "The check is more than 6 hours old; run it again" }
        guard listings[sourceID]?.count == dc.fileCount else { return "The card changed since the check; run it again" }
        return nil
    }

    /// Erases a checked card (exFAT, same name) after saving a manifest of what was on it to <library>/.r5sync/cards/.
    /// Canon still recommends a final in-camera format; the camera recreates its folders either way.
    func formatCard(sourceID: String, confirmName: String) async -> (ok: Bool, message: String) {
        if let b = formatBlocker(sourceID: sourceID) { return (false, b) }
        guard let card = sources.first(where: { $0.id == sourceID }) as? CardSource else { return (false, "Not a card") }
        let name = card.volume.lastPathComponent
        guard confirmName == name else { return (false, "Type the card's name (\(name)) to confirm") }
        // Only removable, external media — never an internal disk.
        let info = Self.diskInfo(card.volume.path)
        guard let dev = info["DeviceIdentifier"] as? String, (info["Internal"] as? Bool) == false,
              (info["RemovableMediaOrExternalDevice"] as? Bool ?? info["Removable"] as? Bool ?? info["Ejectable"] as? Bool) == true
        else { return (false, "Refusing: \(card.volume.path) doesn't look like a removable memory card") }

        // Manifest: every file, its size, date and where its verified copies are.
        let roots = await copyRoots()
        let byDate = organizeByDate
        let rows: [[String: Any]] = (listings[sourceID] ?? []).map { f in
            var r: [String: Any] = ["name": f.name, "size": f.size, "date": f.date.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull()]
            for (label, root) in roots { if let c = Self.findCopy(of: f, in: root, byDate: byDate) {
                r[label.lowercased()] = c.rel; r["sha256"] = checksums(for: root)[c.rel] ?? r["sha256"] ?? NSNull() } }
            return r
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let manifest = destination.appendingPathComponent(".r5sync/cards/\(name)-\(stamp).json")
        do {
            try FileManager.default.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["card": name, "device": dev, "formatted": stamp, "files": rows],
                                       options: [.prettyPrinted, .sortedKeys]).write(to: manifest)
        } catch { return (false, "Couldn't save the card manifest: \(error.localizedDescription)") }

        warn("Formatting \(name) (\(dev)) — manifest saved to \(manifest.path)")
        let out = await Task.detached { Self.run("/usr/sbin/diskutil", ["eraseVolume", "ExFAT", name, dev]) }.value
        if out.status == 0 {
            deepChecks[sourceID] = nil
            ok("\(name) erased. Put it back in the camera and format it there once more (Canon recommends it).")
            return (true, "Card erased. Manifest: \(manifest.path)")
        }
        err("Format failed: \(out.output)")
        return (false, "diskutil failed: \(out.output)")
    }

    nonisolated static func diskInfo(_ path: String) -> [String: Any] {
        let r = run("/usr/sbin/diskutil", ["info", "-plist", path])
        guard r.status == 0, let d = r.output.data(using: .utf8),
              let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return [:] }
        return p
    }

    nonisolated static func run(_ exe: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
