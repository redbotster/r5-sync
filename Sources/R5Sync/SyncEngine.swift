import Foundation
import ImageCaptureCore
import AppKit

struct LogLine: Identifiable {
    enum Level: String { case info, ok, warn, error }
    let id = UUID()
    var time = Date()
    let level: Level
    let text: String
}

struct SourceStats {
    var files = 0
    var bytes: Int64 = 0
    var newFiles = 0
    var newBytes: Int64 = 0
    var duplicates = 0          // same shot recorded on both cards (each is copied once)
}

struct SyncProgress {
    var phase = "Downloading"
    var index = 0
    var total = 0
    var currentName = ""
    var bytesDone: Int64 = 0
    var bytesTotal: Int64 = 0
    var started = Date()
    var copied = 0
    var skipped = 0
    var failed = 0

    var fraction: Double { bytesTotal > 0 ? Double(bytesDone) / Double(bytesTotal) : 0 }
    var bytesPerSecond: Double {
        let t = Date().timeIntervalSince(started)
        return t > 1 ? Double(bytesDone) / t : 0
    }
    var eta: TimeInterval? {
        let bps = bytesPerSecond
        return bps > 0 ? Double(bytesTotal - bytesDone) / bps : nil
    }
}

@MainActor
final class SyncEngine: NSObject, ObservableObject, ICDeviceBrowserDelegate {
    @Published private(set) var sources: [PhotoSource] = []
    @Published private(set) var stats: [String: SourceStats] = [:]
    @Published private(set) var scanning = false
    @Published var syncing = false
    @Published var progress = SyncProgress()
    @Published private(set) var log: [LogLine] = []
    @Published var destination: URL {
        didSet { if persistSettings { Self.defaults.set(destination.path, forKey: "destination") }; rescan(); onDestinationChanged?(destination) }
    }
    @Published var organizeByDate: Bool {
        didSet { if persistSettings { Self.defaults.set(organizeByDate, forKey: "organizeByDate") }; rescan() }
    }
    var onSyncFinished: ((SyncResult) -> Void)?
    var onDestinationChanged: ((URL) -> Void)?

    /// Shared between the GUI app and the `r5sync` CLI.
    nonisolated static var savedDestination: URL {
        URL(fileURLWithPath: defaults.string(forKey: "destination")
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Pictures/R5"))
    }
    nonisolated(unsafe) static let defaults = UserDefaults(suiteName: "local.r5sync.shared")!
    /// Set when a Canon camera is on the USB bus but macOS's camera service isn't exposing it.
    @Published private(set) var diagnosis: String?
    /// Per source: is every file already copied to the Mac (and NAS)? Updated after scans and syncs.
    @Published private(set) var safety: [String: SafeStatus] = [:]
    @Published private(set) var checkingSafety = false
    /// Folders to copy the library into after each sync (Google Drive for desktop, iCloud Drive, a disk…).
    @Published var extraBackups: [ExtraBackup] = [] {
        didSet { if persistSettings { Self.defaults.set(try? JSONEncoder().encode(extraBackups), forKey: "extraBackups") } }
    }
    /// Read every NAS / backup copy back and compare SHA-256 (slower, catches silent corruption).
    @Published var verifyChecksums = false {
        didSet { if persistSettings { Self.defaults.set(verifyChecksums, forKey: "verifyChecksums") } }
    }
    var listings: [String: [RemoteFile]] = [:]
    /// Problem files on the connected cards: empty on the card, or failed to copy (with the reason).
    @Published var issues: [CardIssue] = []
    /// Byte-for-byte checks of each card's copies (by source id). Formatting a card requires a clean one.
    @Published var deepChecks: [String: DeepCheck] = [:]
    /// When set, a sync only copies these file names (the Retry button).
    var retryOnly: Set<String>?
    var lastVerify: [String: Any]?
    private var checksumStores: [String: ChecksumStore] = [:]
    func checksums(for root: URL) -> ChecksumStore {
        if let c = checksumStores[root.path] { return c }
        let c = ChecksumStore(root: root); checksumStores[root.path] = c; return c
    }
    /// Optional structured event stream (used by the CLI's --json mode).
    var eventSink: ((_ type: String, _ fields: [String: Any]) -> Void)?
    private(set) var enumeratedLocalDevices = false
    private var startedAt = Date()
    private(set) var lastResult: SyncResult?
    var syncRunID = 0

    /// Which shots to sync, by capture date. Applies to the UI and to syncs that don't pass their own range.
    @Published var rangePreset: RangePreset {
        didSet { if persistSettings { Self.defaults.set(rangePreset.rawValue, forKey: "rangePreset") }; rescan() }
    }
    @Published var customSince: Date { didSet { if rangePreset == .custom { rescan() } } }
    @Published var customUntil: Date { didSet { if rangePreset == .custom { rescan() } } }

    var activeRange: DateRange {
        rangePreset == .custom ? DateRange(since: customSince, until: customUntil) : rangePreset.range()
    }

    /// Optional network-share mirror (e.g. Synology). Runs after every sync when enabled.
    @Published var nasTarget: NASTarget? {
        didSet {
            guard persistSettings else { return }
            Self.defaults.set(nasTarget?.shareURL.absoluteString, forKey: "nasShareURL")
            Self.defaults.set(nasTarget?.subpath, forKey: "nasSubpath")
        }
    }
    @Published var nasEnabled: Bool {
        didSet { if persistSettings { Self.defaults.set(nasEnabled, forKey: "nasEnabled") } }
    }
    private(set) var lastMirror: MirrorResult?

    var nasStatusText: String {
        guard let t = nasTarget else { return "Not set up" }
        guard let root = t.mountedRoot() else { return "\(t.label) — not mounted (will connect when needed)" }
        let v = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Network volumes often report 0 for "important usage"; fall back to plain available capacity.
        let free = [v?.volumeAvailableCapacityForImportantUsage, v?.volumeAvailableCapacity.map(Int64.init)]
            .compactMap { $0 }.first { $0 > 0 }
        return "\(t.label) — connected" + (free.map { ", \(fmtBytes($0)) free" } ?? "")
    }

    @Published var autoSync: Bool {
        didSet { if persistSettings { Self.defaults.set(autoSync, forKey: "autoSync") } }
    }

    /// When false, changing settings affects this run only (CLI one-off overrides).
    var persistSettings = true
    private let browser = ICDeviceBrowser()
    private var cameras: [CameraSource] = []
    private var cards: [CardSource] = []
    var cancelRequested = false
    private var autoSyncedSources: Set<String> = []
    private var rescanTask: Task<Void, Never>?

    nonisolated(unsafe) static let dayFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()

    override init() {
        let d = Self.defaults
        destination = URL(fileURLWithPath: d.string(forKey: "destination")
                          ?? (NSHomeDirectory() as NSString).appendingPathComponent("Pictures/R5"))
        organizeByDate = d.object(forKey: "organizeByDate") as? Bool ?? true
        autoSync = d.object(forKey: "autoSync") as? Bool ?? false
        nasTarget = d.string(forKey: "nasShareURL").flatMap(URL.init(string:)).map {
            NASTarget(shareURL: $0, subpath: d.string(forKey: "nasSubpath") ?? "")
        }
        nasEnabled = d.object(forKey: "nasEnabled") as? Bool ?? false
        rangePreset = RangePreset(rawValue: d.string(forKey: "rangePreset") ?? "") ?? .all
        customSince = Calendar.current.startOfDay(for: Date().addingTimeInterval(-7 * 86400))
        customUntil = Date()
        super.init()
        log = Self.loadHistory()
        persistSettings = false
        extraBackups = d.data(forKey: "extraBackups").flatMap { try? JSONDecoder().decode([ExtraBackup].self, from: $0) } ?? []
        verifyChecksums = d.bool(forKey: "verifyChecksums")
        persistSettings = true
    }

    /// The activity log persists in ~/Library/Logs/R5Sync.log; the window shows the most recent 500 lines from it,
    /// so history survives restarts. The file is trimmed to its last ~2 MB when it grows past 5 MB.
    private static func loadHistory() -> [LogLine] {
        guard var data = try? Data(contentsOf: logURL) else { return [] }
        if data.count > 5_000_000 {
            data = data.suffix(2_000_000)
            if let nl = data.firstIndex(of: 10) { data = data[(nl + 1)...] }
            try? Data(data).write(to: logURL)
        }
        let iso = ISO8601DateFormatter()
        let lines = String(decoding: data.suffix(200_000), as: UTF8.self).split(separator: "\n").suffix(500)
        return lines.compactMap { line in
            // 2026-12-12T16:19:34Z [info] text
            let parts = line.split(separator: " ", maxSplits: 2)
            guard parts.count == 3, let t = iso.date(from: String(parts[0])) else { return nil }
            let lv = LogLine.Level(rawValue: String(parts[1].dropFirst().dropLast())) ?? .info
            var l = LogLine(level: lv, text: String(parts[2]))
            l.time = t
            return l
        }
    }

    func start() {
        browser.delegate = self
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: mask)!
        startedAt = Date()
        browser.start()
        info("Looking for cameras and memory cards…")
        if let job = pendingDirect {
            Task { @MainActor in
                await waitUntilSettled(timeout: 60)
                guard !syncing, !sources.filter(\.isReady).isEmpty else {
                    warn("A direct sync is unfinished; it resumes when the card or camera is connected and you run it again.")
                    return
                }
                info("Resuming unfinished direct sync…")
                await syncDirect(job)
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshCards() }
            }
        }
        refreshCards()
    }

    // MARK: Device discovery

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        MainActor.assumeIsolated {
            guard let cam = device as? ICCameraDevice,
                  !cameras.contains(where: { $0.device === cam }) else { return }
            // Card readers also show up as "cameras"; we read those directly from the mounted volume.
            if cam.transportType == ICDeviceTransport.transportTypeMassStorage.rawValue { return }
            let src = CameraSource(device: cam)
            src.onChange = { [weak self] in Task { @MainActor in self?.sourcesChanged() } }
            cameras.append(src)
            info("Camera connected: \(src.displayName). Opening session…")
            src.open()
            sourcesChanged()
        }
    }

    nonisolated func deviceBrowserDidEnumerateLocalDevices(_ browser: ICDeviceBrowser) {
        MainActor.assumeIsolated {
            enumeratedLocalDevices = true
            updateDiagnosis()
        }
    }

    private func updateDiagnosis() {
        let usb = USBProbe.canonDevicesOnBus()
        let old = diagnosis
        // Give the camera service ~15 s (it may be waiting on a permission prompt) before complaining.
        let settled = Date().timeIntervalSince(startedAt) > 15
        if !settled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 16) { [weak self] in self?.updateDiagnosis() }
        }
        if !usb.isEmpty && cameras.isEmpty && enumeratedLocalDevices && settled {
            let speed = usb.contains(where: { $0.highSpeedOnly }) ? " It is also linked at USB 2.0 speed only — try a USB-C 3.x cable / port directly on the Mac." : ""
            diagnosis = "The camera is on USB but macOS isn't giving this app access to it. 1) Allow R5 Sync under System Settings › Privacy & Security › Files & Folders › Removable Volumes (macOS blocks camera access without it). 2) Turn the camera OFF and ON (or replug it) to clear a stuck session. 3) Make sure the camera's Wi-Fi/Bluetooth is off and EOS Utility / Image Capture / browser tabs aren't using it." + speed
        } else {
            diagnosis = nil
        }
        if let d = diagnosis, d != old { warn(d) }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        MainActor.assumeIsolated {
            if let i = cameras.firstIndex(where: { $0.device === device }) {
                let src = cameras.remove(at: i)
                autoSyncedSources.remove(src.id)
                warn("Camera disconnected: \(src.displayName)")
                sourcesChanged()
            }
        }
    }

    private func refreshCards() {
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                         options: [.skipHiddenVolumes]) ?? []
        let photoVols = vols.filter { $0.path != "/" && CardSource.isPhotoCard($0) }
        let old = Set(cards.map(\.volume))
        for v in photoVols where !old.contains(v) { info("Memory card mounted: \(v.lastPathComponent)") }
        cards = photoVols.map { v in cards.first(where: { $0.volume == v }) ?? CardSource(volume: v) }
        sourcesChanged()
    }

    private func sourcesChanged() {
        sources = (cameras as [PhotoSource]) + (cards as [PhotoSource])
        updateDiagnosis()
        for c in cameras where c.isReady && stats[c.id] == nil {
            ok("\(c.displayName) is ready")
        }
        rescan()
    }

    // MARK: Planning

    private struct PlanItem { let file: RemoteFile; let target: URL }

    func rescan() {
        guard !syncing else { return }
        rescanTask?.cancel()
        rescanTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)  // debounce bursts of device events
            guard let self, !Task.isCancelled else { return }
            self.scanning = true
            var newStats: [String: SourceStats] = [:]
            var seen = Set<String>()        // name|size|date across all sources (dual-card recording)
            for src in self.sources where src.isReady {
                do {
                    let files = try await src.listFiles()
                    self.listings[src.id] = files
                    var s = SourceStats()
                    let range = self.activeRange
                    for f in files {
                        s.files += 1; s.bytes += f.size
                        let key = "\(f.name)|\(f.size)|\(f.date?.timeIntervalSince1970 ?? 0)"
                        if !seen.insert(key).inserted { s.duplicates += 1; continue }
                        if range.contains(f.date) && self.plan(f) != nil { s.newFiles += 1; s.newBytes += f.size }
                    }
                    newStats[src.id] = s
                } catch {
                    self.err("Couldn't read \(src.displayName): \(error.localizedDescription)")
                }
            }
            guard !Task.isCancelled else { return }
            let empties = self.sources.flatMap { src in
                (self.listings[src.id] ?? []).filter { $0.size == 0 }.map {
                    CardIssue(name: $0.name, sourceID: src.id, kind: .empty,
                              detail: "0 bytes on the card — the camera never finished writing it, so there is nothing to recover")
                }
            }
            self.issues = self.issues.filter { $0.kind != .empty } .filter { i in self.sources.contains { $0.id == i.sourceID } } + empties
            self.stats = newStats
            self.scanning = false
            self.maybeAutoSync()
            if !self.syncing { Task { await self.checkSafety() } }
        }
    }

    private func maybeAutoSync() {
        guard autoSync, !syncing else { return }
        for src in sources where src.isReady && !autoSyncedSources.contains(src.id) {
            if let s = stats[src.id], s.newFiles > 0 {
                autoSyncedSources.insert(src.id)
                info("Auto-sync: \(s.newFiles) new file(s) on \(src.displayName)")
                sync()
                return
            }
        }
    }

    /// Where this file should land, or nil if we already have it.
    private func plan(_ f: RemoteFile) -> URL? {
        if f.size == 0 { return nil }   // empty on the card itself (failed write in camera): nothing to copy
        var folder = syncDest
        if organizeByDate {
            folder.appendPathComponent(f.date.map { Self.dayFormat.string(from: $0) } ?? "Undated")
        }
        let fm = FileManager.default
        let base = (f.name as NSString).deletingPathExtension
        let ext = (f.name as NSString).pathExtension
        // Check name, then "name (2)", "name (3)"… — Canon's counter rolls over at 9999,
        // so two different shots can share a filename.
        for n in 1...50 {
            let name = n == 1 ? f.name : "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            let url = folder.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return url }  // free slot
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            if size == f.size && size > 0 { return nil }  // already synced
            if size == 0 { return url }                    // broken earlier import — replace it
        }
        return nil
    }

    // MARK: Sync

    /// Waits until device discovery has settled and every source has been scanned (CLI use).
    func waitUntilSettled(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        let started = Date()
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let elapsed = Date().timeIntervalSince(started)
            guard enumeratedLocalDevices, elapsed > 2 else { continue }
            if sources.contains(where: { !$0.isReady }) { continue }
            if scanning { continue }
            if sources.allSatisfy({ stats[$0.id] != nil }) { return }
        }
    }

    func cancel() { cancelRequested = true; warn("Cancelling after the current file…") }

    func sync(range: DateRange? = nil) {
        Task { _ = await syncNow(range: range) }
    }

    /// Where the running sync writes: the library, or a one-off folder (e.g. straight to the NAS).
    private var destOverride: URL?
    var syncDest: URL { destOverride ?? destination }

    /// Free bytes on a volume. Network shares (AFP) report 0 for "important usage", so fall back.
    nonisolated static func freeSpace(_ url: URL) -> Int64? {
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let i = v?.volumeAvailableCapacityForImportantUsage, i > 0 { return i }
        if let c = v?.volumeAvailableCapacity, c > 0 { return Int64(c) }
        return nil
    }

    /// A direct sync (card/camera → some folder, bypassing the library) that should resume after a relaunch.
    struct DirectSync: Codable { var toNAS: Bool; var path: String?; var since: Date?; var until: Date? }
    var pendingDirect: DirectSync? {
        get { Self.defaults.data(forKey: "pendingDirectSync").flatMap { try? JSONDecoder().decode(DirectSync.self, from: $0) } }
        set { Self.defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "pendingDirectSync") }
    }

    /// Syncs straight into another folder (or the NAS) without storing anything in the local library.
    /// Resumable: it's remembered until it completes, and picked up again when the app relaunches.
    @discardableResult
    func syncDirect(_ job: DirectSync) async -> SyncResult {
        guard !syncing else { return SyncResult(error: "A sync is already running") }
        let dest: URL
        do {
            if job.toNAS {
                guard let t = nasTarget else { return SyncResult(error: "No NAS set up") }
                dest = try await t.resolveFolder(allowUI: false)
            } else if let p = job.path {
                dest = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
            } else { return SyncResult(error: "No destination") }
        } catch {
            err("Direct sync: can't reach the destination: \(error.localizedDescription)")
            return SyncResult(error: error.localizedDescription)
        }
        pendingDirect = job
        destOverride = dest
        defer { destOverride = nil }
        syncing = true
        syncRunID += 1
        cancelRequested = false
        info("Direct sync → \(dest.path) (the local library is not touched)")
        let r = await runSync(range: DateRange(since: job.since, until: job.until))
        if r.error == nil && !cancelRequested && r.failed == 0 { pendingDirect = nil; ok("Direct sync finished.") }
        else if cancelRequested { pendingDirect = nil }
        lastResult = r
        syncing = false
        rescan()
        return r
    }

    /// Runs a full sync and returns the result. Safe to call from the CLI.
    @discardableResult
    func syncNow(range: DateRange? = nil) async -> SyncResult {
        guard !syncing else { return SyncResult(error: "A sync is already running") }
        syncing = true
        syncRunID += 1
        cancelRequested = false
        var r = await runSync(range: range ?? activeRange)
        // Mirror to the NAS even after a partial sync, so whatever did arrive is backed up.
        if nasEnabled, nasTarget != nil, !cancelRequested, r.error == nil || r.copied > 0 {
            let m = await runMirror()
            r.nas = m
        }
        if !extraBackups.filter(\.enabled).isEmpty, !cancelRequested, r.error == nil || r.copied > 0 {
            r.extras = await runExtraBackups()
        }
        lastResult = r
        syncing = false
        Notifier.syncFinished(r)
        rescan()
        onSyncFinished?(r)
        return r
    }

    /// Copies the local library to the NAS on its own (the "Copy to NAS now" button / `r5sync nas`).
    @discardableResult
    func mirrorNow() async -> MirrorResult {
        guard !syncing else { return MirrorResult(error: "A sync is already running") }
        guard nasTarget != nil else { return MirrorResult(error: "No NAS folder set up") }
        syncing = true
        syncRunID += 1
        cancelRequested = false
        let m = await runMirror()
        lastResult = SyncResult(error: m.error, nas: m)
        syncing = false
        return m
    }

    private func runMirror() async -> MirrorResult {
        guard let target = nasTarget else { return MirrorResult(error: "No NAS folder set up") }
        info("NAS: connecting to \(target.label)…")
        let nasDir: URL
        do { nasDir = try await target.resolveFolder(allowUI: true) } catch {
            err("NAS: \(error.localizedDescription)")
            lastMirror = MirrorResult(error: error.localizedDescription); return lastMirror!
        }
        guard let lock = SyncLock(dir: nasDir) else {
            err("NAS: another R5 Sync is already copying to \(target.label)")
            return MirrorResult(error: "Another copy to this NAS folder is running")
        }
        defer { lock.release() }

        let r = await copyTree(to: nasDir, label: "NAS", include: { _ in true })
        lastMirror = r
        return r
    }

    /// Copies the local library into `dir` (same relative paths), skipping what's already there with the same size.
    /// Never deletes anything at the destination. With `verifyChecksums`, every copy is read back and its SHA-256
    /// compared with the library's fingerprint.
    func copyTree(to dir: URL, label: String, include: @escaping @Sendable (String) -> Bool) async -> MirrorResult {
        let fm = FileManager.default
        let local = destination.standardizedFileURL
        let work: [(src: URL, dst: URL, rel: String, size: Int64)] = await Task.detached {
            var out: [(URL, URL, String, Int64)] = []
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
            guard let e = fm.enumerator(at: local, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
            for case let url as URL in e {
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
                let size = Int64(v.fileSize ?? 0)
                guard size > 0 else { continue }
                let rel = String(url.standardizedFileURL.path.dropFirst(local.path.count + 1))
                guard include(rel) else { continue }
                let dst = dir.appendingPathComponent(rel)
                let have = ((try? fm.attributesOfItem(atPath: dst.path))?[.size] as? NSNumber)?.int64Value
                if have != size { out.append((url, dst, rel, size)) }
            }
            return out.sorted { $0.2 < $1.2 }
        }.value

        var result = MirrorResult()
        let total = work.reduce(Int64(0)) { $0 + $1.size }
        if work.isEmpty { ok("\(label): already up to date"); return result }
        if let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage, free > 0, total > free {
            let msg = "\(label): not enough space (need \(fmtBytes(total)), \(fmtBytes(free)) free)"
            err(msg); return MirrorResult(error: msg)
        }
        progress = SyncProgress(phase: "Copying to \(label)", total: work.count, bytesTotal: total)
        info("\(label): copying \(work.count) file(s), \(fmtBytes(total))\(verifyChecksums ? ", verifying checksums" : "")")
        let store = checksums(for: local)
        let verify = verifyChecksums

        var consecutive = 0
        for (i, w) in work.enumerated() {
            if cancelRequested { warn("\(label): cancelled."); break }
            if consecutive >= 3 {
                result.error = "\(label) stopped responding (3 files in a row failed). Check that it's connected, then try again."
                err(result.error!); break
            }
            progress.index = i + 1
            progress.currentName = w.rel
            var lastErr = ""
            var good = false
            let expected = store[w.rel]
            for (attempt, delay) in [0, 3, 10].enumerated() {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                do {
                    let fresh: String? = try await Task.detached { () -> String? in
                        try fm.createDirectory(at: w.dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let tmp = w.dst.deletingLastPathComponent().appendingPathComponent(".r5sync-partial-\(UUID().uuidString)")
                        defer { try? fm.removeItem(at: tmp) }
                        try fm.copyItem(at: w.src, to: tmp)
                        let got = ((try? fm.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.int64Value ?? -1
                        guard got == w.size else { throw SyncError("size mismatch (\(got) vs \(w.size))") }
                        var computed: String?
                        if verify {
                            let want = try expected ?? ChecksumStore.sha256(w.src)
                            let have = try ChecksumStore.sha256(tmp)
                            guard have == want else { throw SyncError("checksum mismatch after copy") }
                            computed = expected == nil ? want : nil
                        }
                        if fm.fileExists(atPath: w.dst.path) { try fm.removeItem(at: w.dst) }
                        try fm.moveItem(at: tmp, to: w.dst)
                        return computed
                    }.value
                    if let fresh { store.set(w.rel, fresh) }
                    good = true
                    if attempt > 0 { ok("\(label): \(w.rel) succeeded on retry \(attempt)") }
                    break
                } catch { lastErr = error.localizedDescription }
            }
            if good { result.copied += 1; result.bytes += w.size; consecutive = 0 }
            else { result.failed += 1; result.failedFiles.append(w.rel); consecutive += 1; err("\(label): \(w.rel) failed: \(lastErr)") }
            progress.bytesDone += w.size
            eventSink?("nas_file", ["index": i + 1, "total": work.count, "name": w.rel, "ok": good, "target": label])
        }
        store.save()
        let summary = "\(label): \(result.copied) copied, \(result.failed) failed (\(fmtBytes(Int64(progress.bytesPerSecond)))/s)"
        if result.failed > 0 || result.error != nil { warn(summary) } else { ok(summary) }
        return result
    }

    // MARK: Extra backup folders

    /// Copies the library into every enabled extra backup folder (Google Drive, iCloud Drive, a disk…).
    func runExtraBackups() async -> [String: MirrorResult] {
        var out: [String: MirrorResult] = [:]
        for b in extraBackups where b.enabled && !cancelRequested {
            let dir = URL(fileURLWithPath: b.path, isDirectory: true)
            do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
                err("\(b.label): can't write there (\(error.localizedDescription))")
                out[b.path] = MirrorResult(error: error.localizedDescription); continue
            }
            let mode = b.mode
            let r = await copyTree(to: dir, label: b.label, include: { rel in
                mode == .everything || rel.contains("/Edits/") || rel.contains("/Exports/")
            })
            out[b.path] = r
        }
        return out
    }

    /// "Back up now": NAS (if set up) plus every extra folder.
    func backupNow() async -> SyncResult {
        guard !syncing else { return SyncResult(error: "A sync is already running") }
        syncing = true; syncRunID += 1; cancelRequested = false
        var r = SyncResult()
        if nasTarget != nil && nasEnabled { r.nas = await runMirror() }
        r.extras = await runExtraBackups()
        lastResult = r
        syncing = false
        Notifier.backupFinished(r)
        Task { await checkSafety() }
        return r
    }

    // MARK: Safe to format

    /// Is each file on each card already on the Mac (and on the NAS, if set up)? Matched by name + size in the
    /// shoot's date folder. Never mounts or prompts: the NAS is only checked when it's already connected.
    func checkSafety() async {
        guard !checkingSafety else { return }
        checkingSafety = true
        defer { checkingSafety = false }
        let local = destination
        let byDate = organizeByDate
        let nasRoot: URL? = nasTarget.flatMap { t in
            t.mountedRoot().map { t.subpath.isEmpty ? $0 : $0.appendingPathComponent(t.subpath, isDirectory: true) }
        }
        for src in sources where src.isReady {
            guard let files = listings[src.id] else { continue }
            let status: SafeStatus = await Task.detached {
                let fm = FileManager.default
                var st = SafeStatus(nasChecked: nasRoot != nil)
                var seen = Set<String>()
                for f in files {
                    let key = "\(f.name)|\(f.size)"
                    guard seen.insert(key).inserted else { continue }   // second card's copy of the same shot
                    if f.size == 0 { st.empty += 1; continue }   // nothing on the card to lose
                    st.total += 1
                    let day = byDate ? (f.date.map { SyncEngine.dayFormat.string(from: $0) } ?? "Undated") + "/" : ""
                    func has(_ root: URL) -> Bool {
                        let base = (f.name as NSString).deletingPathExtension, ext = (f.name as NSString).pathExtension
                        for n in 1...5 {
                            let name = n == 1 ? f.name : "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
                            // stat() only: attributesOfItem also lists extended attributes, one extra SMB round trip per file.
                            var sb = stat()
                            guard stat(root.appendingPathComponent(day + name).path, &sb) == 0 else { return false }
                            if Int64(sb.st_size) == f.size { return true }
                        }
                        return false
                    }
                    let mac = has(local), nas = nasRoot.map(has) ?? false
                    if mac { st.onMac += 1 }
                    if nas { st.onNAS += 1 }
                    if mac && nas { st.onBoth += 1 }
                    if !mac && !nas { st.missingCount += 1; if st.missing.count < 10 { st.missing.append(f.name) } }
                }
                return st
            }.value
            safety[src.id] = status
        }
    }

    // MARK: Verify

    /// Re-reads every library file (and optionally its NAS copy) and compares SHA-256 with the fingerprints taken at
    /// import. Files imported before fingerprints existed get one now.
    func verifyLibrary(nas: Bool) async -> [String: Any] {
        guard !syncing else { return ["error": "A sync is running"] }
        syncing = true; syncRunID += 1; cancelRequested = false
        defer { syncing = false }
        let local = destination.standardizedFileURL
        let store = checksums(for: local)
        var nasDir: URL?
        if nas, let t = nasTarget { nasDir = try? await t.resolveFolder(allowUI: true) }
        let files: [(URL, String)] = await Task.detached {
            var out: [(URL, String)] = []
            let fm = FileManager.default
            guard let e = fm.enumerator(at: local, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
            for case let u as URL in e where (try? u.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                out.append((u, String(u.standardizedFileURL.path.dropFirst(local.path.count + 1))))
            }
            return out.sorted { $0.1 < $1.1 }
        }.value
        progress = SyncProgress(phase: nasDir == nil ? "Verifying library" : "Verifying library and NAS", total: files.count)
        info("Verify: checking \(files.count) file(s)\(nasDir == nil ? "" : " and their NAS copies")…")
        var ok = 0, added = 0, bad: [String] = [], nasBad: [String] = [], nasMissing = 0
        for (i, (u, rel)) in files.enumerated() {
            if cancelRequested { break }
            progress.index = i + 1; progress.currentName = rel
            let nasURL = nasDir?.appendingPathComponent(rel)
            let (h, nh): (String?, String?) = await Task.detached {
                (try? ChecksumStore.sha256(u), nasURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? try? ChecksumStore.sha256($0) : "missing" })
            }.value
            guard let h else { bad.append(rel); continue }
            if let want = store[rel] { if want == h { ok += 1 } else { bad.append(rel); err("Verify: \(rel) has changed since import (checksum mismatch)") } }
            else { store.set(rel, h); added += 1 }
            if let nh {
                if nh == "missing" { nasMissing += 1 } else if nh != h { nasBad.append(rel); err("Verify: NAS copy of \(rel) differs") }
            }
        }
        store.save()
        let summary = "Verify: \(ok) match, \(added) fingerprinted now, \(bad.count) changed or unreadable" +
            (nasDir == nil ? "" : ", NAS: \(nasBad.count) differ, \(nasMissing) missing")
        if bad.isEmpty && nasBad.isEmpty { self.ok(summary) } else { warn(summary) }
        return ["matched": ok, "fingerprinted": added, "changed": bad, "nas_checked": nasDir != nil,
                "nas_different": nasBad, "nas_missing": nasMissing, "summary": summary]
    }

    private func runSync(range: DateRange) async -> SyncResult {
        guard !sources.filter(\.isReady).isEmpty else {
            err(diagnosis ?? "No camera or memory card found.")
            return SyncResult(error: diagnosis ?? "No camera or memory card found")
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: syncDest, withIntermediateDirectories: true)
        guard let lock = SyncLock(dir: syncDest) else {
            err("Another R5 Sync (app or CLI) is already syncing to this folder.")
            return SyncResult(error: "Another sync is already running for this syncDest")
        }
        defer { lock.release() }
        let staging = syncDest.appendingPathComponent(".r5sync-incoming", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            err("Can't write to \(syncDest.path): \(error.localizedDescription)")
            return SyncResult(error: "Can't write to \(syncDest.path): \(error.localizedDescription)")
        }
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Syncing photos")
        defer { ProcessInfo.processInfo.endActivity(activity); try? fm.removeItem(at: staging) }

        // Build the work list.
        var items: [PlanItem] = []
        var reserved = Set<String>()
        var emptyOnCard: [String] = []
        for src in sources where src.isReady {
            guard let files = try? await src.listFiles() else { continue }
            for f in files.sorted(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }) {
                if f.size == 0 && range.contains(f.date) { if !emptyOnCard.contains(f.name) { emptyOnCard.append(f.name) }; continue }
                if let only = retryOnly, !only.contains(f.name) { continue }
                guard range.contains(f.date), let t = plan(f), !reserved.contains(t.path) else { continue }
                reserved.insert(t.path)
                items.append(PlanItem(file: f, target: t))
            }
        }
        if !emptyOnCard.isEmpty {
            warn("Skipping \(emptyOnCard.count) file(s) that are 0 bytes on the card itself (the camera never finished writing them): \(emptyOnCard.prefix(8).joined(separator: ", "))")
        }
        progress = SyncProgress(total: items.count, bytesTotal: items.reduce(0) { $0 + $1.file.size })
        if !range.isAll { info("Date filter: \(range.label)") }
        // Never fill the disk: keep 5 GB headroom.
        if let free = Self.freeSpace(syncDest), progress.bytesTotal > free - 5_000_000_000 {
            let msg = "Not enough space: need \(fmtBytes(progress.bytesTotal)), only \(fmtBytes(free)) free on the syncDest disk. Narrow the date range or pick a bigger syncDest."
            err(msg)
            return SyncResult(error: msg)
        }
        if items.isEmpty { ok("Everything is already synced."); return SyncResult() }
        info("Syncing \(items.count) file(s), \(fmtBytes(progress.bytesTotal)) → \(syncDest.path)")
        // Copy each new file on to the NAS while the next one downloads (the post-sync mirror then has little left).
        var nasFeed: AsyncStream<(URL, String, Int64)>.Continuation?
        var nasWorker: Task<Int, Never>?
        if destOverride == nil, nasEnabled, let t = nasTarget, let nasDir = try? await t.resolveFolder(allowUI: false) {
            let (stream, cont) = AsyncStream<(URL, String, Int64)>.makeStream()
            nasFeed = cont
            nasWorker = Task.detached(priority: .utility) {
                var n = 0
                for await (src, rel, size) in stream where SyncEngine.copyIfNeeded(src, to: nasDir.appendingPathComponent(rel), size: size) { n += 1 }
                return n
            }
            info("NAS: copying each photo to \(t.label) as it arrives")
        }
        defer { nasFeed?.finish() }

        var failedNames: [String] = []
        var consecutiveFailures = 0
        var abortReason: String?
        for (i, item) in items.enumerated() {
            if cancelRequested { warn("Cancelled."); break }
            if consecutiveFailures >= 3 {
                abortReason = sources.contains(where: { $0.isReady && $0.kind == .camera })
                    ? "The camera stopped sending data (3 files in a row failed). Turn the camera OFF and ON, then press Sync again — already-copied files are kept and skipped. A USB 3 cable plugged straight into the Mac, or a card reader, is more reliable."
                    : "The card stopped returning data (3 files in a row failed). Eject the card, reseat it in the reader, then press Sync again — already-copied files are kept and skipped."
                err(abortReason!)
                break
            }
            progress.index = i + 1
            progress.currentName = item.file.name
            let good = await copy(item, staging: staging)
            if good {
                progress.copied += 1; consecutiveFailures = 0
                issues.removeAll { $0.kind == .failed && $0.name == item.file.name }
                if destOverride == nil {
                    let root = destination.standardizedFileURL, target = item.target.standardizedFileURL
                    let rel = String(target.path.dropFirst(root.path.count + 1))
                    nasFeed?.yield((target, rel, item.file.size))
                    Task.detached(priority: .utility) { try? ThumbnailCache.build(root: root, rel: rel) }  // library is ready sooner
                }
            } else {
                progress.failed += 1; failedNames.append(item.file.name); consecutiveFailures += 1
                let src = sources.first { s in listings[s.id]?.contains { $0.id == item.file.id } == true }?.id ?? ""
                issues.removeAll { $0.kind == .failed && $0.name == item.file.name }
                issues.append(CardIssue(name: item.file.name, sourceID: src, kind: .failed, detail: lastCopyError))
            }
            progress.bytesDone += item.file.size
            eventSink?("file", ["index": i + 1, "total": items.count, "name": item.file.name,
                                "bytes": item.file.size, "ok": good, "path": good ? item.target.path : NSNull(),
                                "bytes_done": progress.bytesDone, "bytes_total": progress.bytesTotal,
                                "bytes_per_second": Int64(progress.bytesPerSecond)])
        }

        nasFeed?.finish()
        if let w = nasWorker {
            progress.phase = "Finishing NAS copies"
            let n = await w.value
            if n > 0 { ok("NAS: \(n) file(s) copied during the import") }
        }
        let p = progress
        let mins = Date().timeIntervalSince(p.started) / 60
        checksums(for: syncDest.standardizedFileURL).save()
        let summary = "Done: \(p.copied) copied, \(p.failed) failed (\(String(format: "%.1f", mins)) min, \(fmtBytes(Int64(p.bytesPerSecond)))/s)"
        if p.failed > 0 { warn(summary + " — press Sync again to retry failures.") } else { ok(summary) }
        NSSound(named: p.failed > 0 ? "Basso" : "Glass")?.play()
        return SyncResult(copied: p.copied, failed: p.failed, failedFiles: failedNames,
                          bytes: p.bytesDone, seconds: Date().timeIntervalSince(p.started),
                          error: abortReason, cancelled: cancelRequested)
    }

    private var lastCopyError = ""

    /// Copies `src` to `dst` through a temp name unless `dst` already has the same size. Returns true if it copied.
    nonisolated static func copyIfNeeded(_ src: URL, to dst: URL, size: Int64) -> Bool {
        let fm = FileManager.default
        if ((try? fm.attributesOfItem(atPath: dst.path))?[.size] as? NSNumber)?.int64Value == size { return false }
        do {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmp = dst.deletingLastPathComponent().appendingPathComponent(".r5sync-partial-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try fm.copyItem(at: src, to: tmp)
            guard ((try? fm.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.int64Value == size else { return false }
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.moveItem(at: tmp, to: dst)
            return true
        } catch { return false }
    }

    /// Downloads one file to staging, verifies it, then atomically moves it into place.
    private func copy(_ item: PlanItem, staging: URL) async -> Bool {
        let fm = FileManager.default
        let f = item.file
        let tmpName = UUID().uuidString + "." + (f.name as NSString).pathExtension
        let delays: [UInt64] = [0, 2, 5, 10]
        var lastError = "unknown error"

        for (attempt, delay) in delays.enumerated() {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
            do {
                let got = try await f.fetch(staging, tmpName)
                let size = ((try? fm.attributesOfItem(atPath: got.path))?[.size] as? NSNumber)?.int64Value ?? -1
                guard size > 0, f.size <= 0 || size == f.size else {
                    try? fm.removeItem(at: got)
                    throw SyncError("size mismatch (got \(fmtBytes(max(size, 0))), expected \(fmtBytes(f.size)))")
                }
                try fm.createDirectory(at: item.target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: item.target.path) { try fm.removeItem(at: item.target) }  // 0-byte leftover
                let precomputed = ChecksumStore.take(for: got)
                try fm.moveItem(at: got, to: item.target)
                if let d = f.date {
                    try? fm.setAttributes([.creationDate: d, .modificationDate: d], ofItemAtPath: item.target.path)
                }
                // Fingerprint the new file (fast on local disk) so later backups and `verify` can prove it's intact.
                let root = syncDest.standardizedFileURL
                let target = item.target.standardizedFileURL
                let store = checksums(for: root)
                if let h = precomputed {
                    store.set(String(target.path.dropFirst(root.path.count + 1)), h)
                } else if let h = try? await Task.detached(operation: { try ChecksumStore.sha256(target) }).value {
                    store.set(String(target.path.dropFirst(root.path.count + 1)), h)
                }
                if attempt > 0 { ok("\(f.name) succeeded on retry \(attempt)") }
                return true
            } catch {
                lastError = error.localizedDescription
                if attempt < delays.count - 1 {
                    warn("\(f.name): \(lastError) — retrying")
                }
            }
        }
        err("\(f.name) failed: \(lastError)")
        lastCopyError = lastError
        return false
    }

    // MARK: Logging

    private func append(_ l: LogLine.Level, _ s: String) {
        log.append(LogLine(level: l, text: s))
        if log.count > 500 { log.removeFirst(log.count - 500) }
        Self.writeLogFile("[\(l)] \(s)")
        eventSink?("log", ["level": "\(l)", "message": s])
    }

    nonisolated static let logURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/R5Sync.log")
    private static func writeLogFile(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: logURL)
        }
    }
    func info(_ s: String) { append(.info, s) }
    func ok(_ s: String) { append(.ok, s) }
    func warn(_ s: String) { append(.warn, s) }
    func err(_ s: String) { append(.error, s) }
}

func fmtBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

struct SyncResult {
    var copied = 0
    var failed = 0
    var failedFiles: [String] = []
    var bytes: Int64 = 0
    var seconds: TimeInterval = 0
    var error: String?
    var cancelled = false
    var nas: MirrorResult?
    var extras: [String: MirrorResult] = [:]

    var json: [String: Any] {
        ["copied": copied, "failed": failed, "failed_files": failedFiles, "bytes": bytes,
         "seconds": Int(seconds), "cancelled": cancelled, "error": error ?? NSNull(),
         "ok": error == nil && failed == 0 && !cancelled && (nas.map { $0.error == nil && $0.failed == 0 } ?? true),
         "nas": nas?.json ?? NSNull(), "backups": extras.mapValues(\.json)]
    }
}

/// Advisory lock so the GUI and CLI never sync into the same folder at once.
final class SyncLock {
    private let fd: Int32
    init?(dir: URL) {
        let path = dir.appendingPathComponent(".r5sync.lock").path
        fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
    }
    func release() { flock(fd, LOCK_UN); close(fd) }
}

// MARK: - JSON views (control API + CLI)

extension SyncEngine {
    func statusJSON() -> [String: Any] {
        let srcs: [[String: Any]] = sources.map { s in
            let st = stats[s.id]
            return ["id": s.id, "name": s.displayName, "kind": s.kind == .camera ? "camera" : "card",
                    "ready": s.isReady, "detail": s.detail,
                    "files": st?.files ?? NSNull(), "bytes": st?.bytes ?? NSNull(),
                    "new_files": st?.newFiles ?? NSNull(), "new_bytes": st?.newBytes ?? NSNull(),
                    "duplicates": st?.duplicates ?? 0, "safety": safety[s.id]?.json ?? NSNull()]
        }
        let settled = enumeratedLocalDevices && Date().timeIntervalSince(startedAt) > 3 && !scanning && sources.allSatisfy { $0.isReady && stats[$0.id] != nil }
        return ["sources": srcs,
                "new_files": stats.values.reduce(0) { $0 + $1.newFiles },
                "new_bytes": stats.values.reduce(Int64(0)) { $0 + $1.newBytes },
                "destination": destination.path, "organize_by_date": organizeByDate, "auto_sync": autoSync,
                "range_preset": rangePreset.rawValue, "range": activeRange.json,
                "nas": ["enabled": nasEnabled, "share_url": nasTarget?.shareURL.absoluteString ?? NSNull(),
                        "subpath": nasTarget?.subpath ?? "", "mounted_at": nasTarget?.mountedRoot()?.path ?? NSNull(),
                        "status": nasStatusText, "last_result": lastMirror?.json ?? NSNull()] as [String: Any],
                "backups": extraBackups.map { ["path": $0.path, "mode": $0.mode.rawValue, "enabled": $0.enabled, "label": $0.label] },
                "backup_suggestions": ExtraBackup.suggestions(),
                "verify_checksums": verifyChecksums, "notifications": Notifier.enabled,
                "fingerprints": checksums(for: destination.standardizedFileURL).count,
                "scanning": scanning, "syncing": syncing, "settled": settled,
                "issues": issues.map(\.json), "deep_checks": deepChecks.mapValues(\.json),
                "diagnosis": diagnosis ?? NSNull(), "log_file": SyncEngine.logURL.path]
    }

    func progressJSON() -> [String: Any] {
        let p = progress
        return ["syncing": syncing, "run_id": syncRunID,
                "index": p.index, "total": p.total, "current_file": p.currentName,
                "bytes_done": p.bytesDone, "bytes_total": p.bytesTotal,
                "bytes_per_second": Int64(p.bytesPerSecond), "eta_seconds": p.eta.map { Int($0) } ?? NSNull(),
                "phase": p.phase, "copied": p.copied, "failed": p.failed,
                "last_result": lastResult?.json ?? NSNull()]
    }
}

// MARK: - Date filtering

struct DateRange {
    var since: Date?
    var until: Date?
    var isAll: Bool { since == nil && until == nil }

    /// Undated files are only included when there's no filter.
    func contains(_ d: Date?) -> Bool {
        guard !isAll else { return true }
        guard let d else { return false }
        if let since, d < since { return false }
        if let until, d > until { return false }
        return true
    }

    var label: String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        switch (since, until) {
        case (nil, nil): return "all dates"
        case let (s?, nil): return "since \(f.string(from: s))"
        case let (nil, u?): return "until \(f.string(from: u))"
        case let (s?, u?): return "\(f.string(from: s)) – \(f.string(from: u))"
        }
    }

    var json: [String: Any] {
        let f = ISO8601DateFormatter()
        return ["since": since.map { f.string(from: $0) } ?? NSNull(), "until": until.map { f.string(from: $0) } ?? NSNull()]
    }

    /// Parses "48h", "7d", "90m", "2026-12-10", or a full ISO-8601 timestamp.
    static func parseDate(_ s: String, endOfDay: Bool = false) -> Date? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        if let unit = t.last, "mhdw".contains(unit), let n = Double(t.dropLast()) {
            let mult: Double = ["m": 60, "h": 3600, "d": 86400, "w": 604800][String(unit)]!
            return Date().addingTimeInterval(-n * mult)
        }
        if let d = ISO8601DateFormatter().date(from: s) { return d }
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd"
        if let d = df.date(from: s) { return endOfDay ? d.addingTimeInterval(86399) : d }
        return nil
    }
}

enum RangePreset: String, CaseIterable, Identifiable {
    case all, last24h, last48h, last7d, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "All photos"
        case .last24h: return "Last 24 hours"
        case .last48h: return "Last 48 hours"
        case .last7d: return "Last 7 days"
        case .custom: return "Custom range…"
        }
    }
    func range() -> DateRange {
        let now = Date()
        switch self {
        case .all, .custom: return DateRange()
        case .last24h: return DateRange(since: now.addingTimeInterval(-86400))
        case .last48h: return DateRange(since: now.addingTimeInterval(-2 * 86400))
        case .last7d: return DateRange(since: now.addingTimeInterval(-7 * 86400))
        }
    }
}
