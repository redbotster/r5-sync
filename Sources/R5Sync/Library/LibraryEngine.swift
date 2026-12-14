import Photos
import AVFoundation
import Foundation
import AppKit
import Vision

struct LibraryJob {
    var kind: String          // thumbnails | curate | ai-curate | export | ai-edit | xmp
    var title: String
    var index = 0
    var total = 0
    var current = ""
    var failed = 0
    var started = Date()
    var costUSD = 0.0

    var json: [String: Any] {
        ["kind": kind, "title": title, "index": index, "total": total, "current": current, "failed": failed,
         "seconds": Int(Date().timeIntervalSince(started)), "cost_usd": (costUSD * 100).rounded() / 100]
    }
}

struct ExportOptions: Codable {
    var maxPixel: Int? = 2048          // nil = full size
    var format: OutputFormat = .jpeg
    var quality: Double = 0.85
    var fromRAW = false                // false = camera's embedded JPEG (fast); true = render the RAW
    var destination: String? = nil     // absolute folder; nil = <day>/Exports/<size>px/
    var useEdits = true                // export a photo's newest edit when it has one
    var folderName: String { maxPixel.map { "\($0)px" } ?? "full" }
}

struct AIEditOptions: Codable {
    var instruction = ""
    var preset: String? = nil          // name of a StylePreset to apply (its instruction + reference)
    var referencePath: String? = nil   // library photo whose look to match
    var consistentLook = true          // bulk: tell Claude the photos are one shoot
    var maxPixel: Int? = nil           // nil = full resolution output
    var format: OutputFormat = .jpeg
    var quality: Double = 0.9
    var economy = false                // Message Batches: half price, results in minutes to hours
}

/// Browsing, curation and post-processing for the synced library. Owns the catalog and runs one job at a time.
/// The running library job's progress, published separately so only progress views redraw on each tick.
@MainActor
final class JobMonitor: ObservableObject {
    @Published var job: LibraryJob?
}

@MainActor
final class LibraryEngine: ObservableObject {
    var catalog: Catalog
    @Published var revision = 0            // bumps whenever records change (drives the UI)
    /// The running job. Progress ticks are published at most ~5×/s: publishing every photo made SwiftUI
    /// redraw the whole window hundreds of times a second and starved the workers (2× slower builds).
    var job: LibraryJob? { didSet { jobChanged(started: (oldValue == nil) != (job == nil)) } }
    private var lastJobPublish = Date.distantPast
    private var jobPublishPending = false
    /// Progress ticks go to `jobMonitor`, which only the progress views observe; the library itself publishes
    /// only when a job starts or ends (busy changes). Publishing ticks from the library redrew the whole window
    /// (grid, sidebar, toolbar) 5×/s, which kept the main thread busy on a 3,600-photo NAS library.
    let jobMonitor = JobMonitor()
    private func jobChanged(started: Bool) {
        if started { objectWillChange.send(); jobMonitor.job = job; lastJobPublish = Date(); return }
        let now = Date()
        if now.timeIntervalSince(lastJobPublish) > 0.2 {
            jobMonitor.job = job; lastJobPublish = now
        } else if !jobPublishPending {
            jobPublishPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.jobPublishPending = false; self.lastJobPublish = Date(); self.jobMonitor.job = self.job
            }
        }
    }
    private var lastRevisionTick = Date.distantPast
    @Published private(set) var lastJob: LibraryJob?
    @Published private(set) var lastMessage: String?
    var cancelRequested: Bool {
        get { cancelToken.cancelled }
        set { cancelToken.cancelled = newValue }
    }
    let cancelToken = CancelToken()
    weak var log: SyncEngine?
    /// A bulk AI edit whose sample is done and which waits for your OK before the rest is sent.
    @Published var pendingBatch: PendingBatch?
    /// The looks from the last "Try 3 looks" request, for the photo they were made for.
    @Published var variants: (rel: String, looks: [LookVariant])?
    private var memo: [String: Any] = [:]
    private var memoKey: MemoKey?
    private var nameFiles: [URL: [String: String]] = [:]

    // Settings (shared defaults with the sync engine)
    @Published var autoThumbnails: Bool { didSet { SyncEngine.defaults.set(autoThumbnails, forKey: "autoThumbnails") } }
    @Published var autoCurate: Bool { didSet { SyncEngine.defaults.set(autoCurate, forKey: "autoCurate") } }
    @Published var autoAICurate: Bool { didSet { SyncEngine.defaults.set(autoAICurate, forKey: "autoAICurate") } }

    init(root: URL) {
        let d = SyncEngine.defaults
        autoThumbnails = d.object(forKey: "autoThumbnails") as? Bool ?? true
        autoCurate = d.object(forKey: "autoCurate") as? Bool ?? true
        autoAICurate = d.object(forKey: "autoAICurate") as? Bool ?? false
        catalog = Catalog(root: root)
    }

    var root: URL { catalog.root }
    var busy: Bool { job != nil }

    func setRoot(_ url: URL) {
        guard url.standardizedFileURL != catalog.root.standardizedFileURL else { return }
        catalog = Catalog(root: url)
        personMatches = nil
        Task {
            await runRefresh()
            _ = await buildThumbnails(rels: nil)   // only the missing ones (a NAS library's thumbnails live on this Mac)
        }
    }

    /// Re-reads the library folder (new originals, removed files).
    func refresh() {
        Task { await runRefresh() }
    }

    func records(folder: String?, filter: LibraryFilter) -> [PhotoRecord] {
        memoized("r|\(folder ?? "*")|\(filter.rawValue)") { catalog.sorted(folder: folder, filter: filter) }
    }

    // MARK: Memo (views ask for the same lists many times per redraw; recompute only when records change)
    private struct MemoKey: Equatable { let revision: Int; let generation: Int; let catalog: ObjectIdentifier }
    func memoized<T>(_ key: String, _ make: () -> T) -> T {
        let k = MemoKey(revision: revision, generation: catalog.generation, catalog: ObjectIdentifier(catalog))
        if memoKey != k { memo.removeAll(keepingCapacity: true); memoKey = k }
        if let v = memo[key] as? T { return v }
        let v = make(); memo[key] = v; return v
    }

    /// Small JSON name maps in .r5sync (scenes.json, shoots.json), cached in memory.
    func readNames(_ file: String) -> [String: String] {
        let url = catalog.metaDir.appendingPathComponent(file)
        if let v = nameFiles[url] { return v }
        let v = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        nameFiles[url] = v; return v
    }
    func writeNames(_ file: String, _ names: [String: String]) {
        let url = catalog.metaDir.appendingPathComponent(file)
        try? FileManager.default.createDirectory(at: catalog.metaDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(names).write(to: url, options: .atomic)
        nameFiles[url] = names
        revision += 1
    }

    func thumbURL(_ rel: String) -> URL { ThumbnailCache.thumbURL(root: root, rel: rel) }
    func previewURL(_ rel: String) -> URL { ThumbnailCache.previewURL(root: root, rel: rel) }
    func originalURL(_ rel: String) -> URL { catalog.url(for: rel) }

    // MARK: Flags

    func setFlag(_ flag: UserFlag, for rels: [String]) {
        pushUndo(rels)
        for r in rels { catalog.update(r) { $0.flag = flag } }
        catalog.save()
        revision += 1
    }

    /// Your star rating, 1…5; nil or 0 clears it.
    func setRating(_ rating: Int?, for rels: [String]) {
        pushUndo(rels)
        let v = rating.flatMap { (1...5).contains($0) ? $0 : nil }
        for r in rels { catalog.update(r) { $0.rating = v } }
        catalog.save()
        revision += 1
    }

    // MARK: Undo (flags and ratings)

    private struct UndoEntry { let rel: String; let flag: UserFlag; let rating: Int? }
    private var undoStack: [[UndoEntry]] = []
    private var redoStack: [[UndoEntry]] = []
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    private func snapshot(_ rels: [String]) -> [UndoEntry] {
        rels.compactMap { r in catalog[r].map { UndoEntry(rel: r, flag: $0.flag, rating: $0.rating) } }
    }
    private func pushUndo(_ rels: [String]) {
        guard !rels.isEmpty else { return }
        undoStack.append(snapshot(rels)); redoStack.removeAll()
        if undoStack.count > 200 { undoStack.removeFirst() }
    }
    private func restore(_ entries: [UndoEntry]) {
        for e in entries { catalog.update(e.rel) { $0.flag = e.flag; $0.rating = e.rating } }
        catalog.save(); revision += 1
    }
    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(snapshot(last.map(\.rel))); restore(last)
        say("Undid change to \(last.count) photo\(last.count == 1 ? "" : "s")")
    }
    func redo() {
        guard let last = redoStack.popLast() else { return }
        undoStack.append(snapshot(last.map(\.rel))); restore(last)
        say("Redid change to \(last.count) photo\(last.count == 1 ? "" : "s")")
    }

    // MARK: After sync

    func afterSync(copied: Int) {
        guard copied > 0 else { return }
        Task {
            await runRefresh()
            if autoCurate || autoAICurate { await curate(folder: nil, ai: autoAICurate, onlyNew: true) }
            else if autoThumbnails { await buildThumbnails(rels: nil) }
        }
    }

    private func runRefresh() async {
        let c = catalog
        await Task.detached { c.scan() }.value
        revision += 1
    }

    func cancel() { if job != nil { cancelRequested = true; say("Cancelling after the current photo…") } }

    // MARK: Job plumbing

    func begin(_ kind: String, _ title: String, total: Int) -> Bool {
        guard job == nil else { say("Another library job is running"); return false }
        cancelRequested = false
        job = LibraryJob(kind: kind, title: title, total: total)
        say(title)
        return true
    }

    func finish(_ summary: String) {
        if let j = job, Date().timeIntervalSince(j.started) > 20 { Notifier.jobFinished(summary) }
        lastJob = job
        job = nil
        catalog.save()
        revision += 1
        say(summary)
    }

    func say(_ s: String) {
        lastMessage = s
        log?.info("Library: " + s)
    }

    /// Runs `work` over items with limited parallelism, updating job progress.
    func forEach<T: Sendable>(_ items: [T], width: Int, name: (T) -> String,
                                      _ work: @escaping @Sendable (T) async throws -> Void) async {
        let named = items.map { (name($0), $0) }
        let token = cancelToken
        await withTaskGroup(of: (String, String?).self) { group in
            var it = named.makeIterator()
            func addNext() -> Bool {
                guard !token.cancelled, let (n, next) = it.next() else { return false }
                group.addTask {
                    do { try await work(next); return (n, nil) } catch { return (n, error.localizedDescription) }
                }
                return true
            }
            for _ in 0..<width { if !addNext() { break } }
            while let (n, error) = await group.next() {
                await MainActor.run { self.progressed(n, error) }
                _ = addNext()
            }
        }
    }

    private func progressed(_ n: String, _ error: String?) {
        job?.index += 1
        job?.current = n
        if let error { job?.failed += 1; log?.warn("Library: \(n): \(error)") }
        // Let new thumbnails / results show up as a job goes, but at most every 2 s (each bump redraws the grid).
        if Date().timeIntervalSince(lastRevisionTick) > 2 { lastRevisionTick = Date(); revision += 1 }
    }

    // MARK: Thumbnails

    @discardableResult
    func buildThumbnails(rels: [String]?, force: Bool = false) async -> Int {
        await runRefresh()
        let root = self.root
        // Newest shoots first: that's what you open after an import.
        let todo = (rels ?? catalog.records.keys.sorted(by: >)).filter { force || !ThumbnailCache.exists(root: root, rel: $0) }
        guard !todo.isEmpty else { return 0 }
        guard begin("thumbnails", "Building thumbnails for \(todo.count) photo(s)…", total: todo.count) else { return 0 }
        let width = min(8, max(4, ProcessInfo.processInfo.activeProcessorCount / 2))
        await forEach(todo, width: width, name: { $0 }) { rel in
            try ThumbnailCache.build(root: root, rel: rel, force: force)
        }
        let made = (job?.index ?? 0) - (job?.failed ?? 0)
        finish("Thumbnails ready (\(made) built)")
        return made
    }

    // MARK: Curation

    /// Local curation, optionally followed by Claude. `folder` nil = every day folder.
    func curate(folder: String?, ai: Bool, onlyNew: Bool = false) async {
        await buildThumbnails(rels: nil)
        let root = self.root
        let fpDir = catalog.metaDir.appendingPathComponent("fp", isDirectory: true)
        try? FileManager.default.createDirectory(at: fpDir, withIntermediateDirectories: true)
        let all = (catalog.sorted(folder: folder, filter: .all) + catalog.sorted(folder: folder, filter: .hidden)).filter { !$0.isVideo }
        let needAnalysis = all.filter { ($0.analysis?.version ?? 0) < PhotoAnalysis.currentVersion || !FileManager.default.fileExists(atPath: Self.fpURL(fpDir, $0.rel).path) }
        if onlyNew && needAnalysis.isEmpty && !ai { return }

        if !needAnalysis.isEmpty {
            guard begin("curate", "Analyzing \(needAnalysis.count) photo(s) on this Mac…", total: needAnalysis.count) else { return }
            let results = ResultBox()
            await forEach(needAnalysis.map(\.rel), width: 3, name: { $0 }) { rel in
                let m = try Curator.analyze(previewURL: ThumbnailCache.previewURL(root: root, rel: rel))
                if let fp = m.featurePrint, let d = Curator.archive(fp) {
                    try? FileManager.default.createDirectory(at: Self.fpURL(fpDir, rel).deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? d.write(to: Self.fpURL(fpDir, rel))
                }
                await results.set(rel, m.analysis)
            }
            for (rel, a) in await results.all { catalog.update(rel) { $0.analysis = a } }
            finish("Analysis done")
        }

        // Decide per day folder (one shoot = one batch).
        let byFolder = Dictionary(grouping: catalog.records.values.filter { folder == nil || $0.folder == folder }, by: \.folder)
        var hidden = 0, best = 0, groups = 0
        // Learn from the photographer's own picks and hides (needs ≥ 8 of each).
        let taste: TasteModel? = {
            let labeled = catalog.records.values.filter { $0.flag != .none && $0.analysis != nil }
            let all = catalog.records.values.compactMap { $0.analysis?.focusSharpness }.sorted()
            guard !all.isEmpty else { return nil }
            let med = all[all.count / 2]
            let m = TasteModel.train(labeled.map { (TasteModel.features($0.analysis!, median: med), $0.flag == .pick) })
            if let m { TasteModel.saved = m; log?.info("Curation: learned your taste from \(m.positives) picks and \(m.negatives) hides") }
            return m ?? TasteModel.saved.flatMap { $0.usable ? $0 : nil }
        }()
        for (_, recs) in byFolder {
            let sorted = recs.filter { $0.analysis != nil }
                .sorted { ($0.captureDate ?? .distantPast, $0.rel) < ($1.captureDate ?? .distantPast, $1.rel) }
            let items = sorted.map { r in
                (rel: r.rel, date: r.captureDate, a: r.analysis!,
                 fp: (try? Data(contentsOf: Self.fpURL(fpDir, r.rel))).flatMap(Curator.unarchive))
            }
            let decisions = Curator.decide(items, taste: taste)
            groups += Set(decisions.values.map(\.group)).count
            for (rel, d) in decisions {
                catalog.update(rel) { r in
                    r.auto = d.verdict; r.score = (d.score * 10).rounded() / 10
                    r.groupID = d.group
                }
                if d.verdict.hides { hidden += 1 }
                if d.verdict == .best { best += 1 }
            }
        }
        applyAIReviews(folder: folder)
        computeScenes(fpDir: fpDir)
        catalog.save()
        revision += 1
        say("Curated: \(best) best-of-set, \(hidden) hidden (blurry/unusable), \(groups) moments")
        if ai { await aiCurate(folder: folder) }
    }

    nonisolated static func fpURL(_ dir: URL, _ rel: String) -> URL { dir.appendingPathComponent(rel + ".fp") }

    /// Re-running the free local curation must not throw away Claude's earlier judgments: re-apply them on top.
    private func applyAIReviews(folder: String?) {
        let recs = catalog.records.values.filter { (folder == nil || $0.folder == folder) && $0.ai != nil }
        let foldersWithAIBest = Set(recs.filter { $0.ai?.bestOfSet == true }.map(\.folder))
        for r in recs {
            guard let ai = r.ai else { continue }
            catalog.update(r.rel) { x in
                if ai.note.hasPrefix("Rescued"), x.auto?.hides == true, x.auto != .utility { x.auto = .keep }
                if let rank = ai.rank {
                    if rank == 1, x.auto == .similar || x.auto == .keep { x.auto = .groupPick }
                    if rank > 1, x.auto == .groupPick || x.auto == .best { x.auto = .similar }
                }
            }
        }
        // Where Claude chose the best of a shoot, its choice replaces the local one.
        for r in catalog.records.values where foldersWithAIBest.contains(r.folder) {
            if r.ai?.bestOfSet == true, r.auto?.hides != true { catalog.update(r.rel) { $0.auto = .best } }
            else if r.auto == .best { catalog.update(r.rel) { $0.auto = .groupPick } }
        }
    }

    // MARK: Scenes

    /// Splits each shoot into scenes (routines, sets, locations): a new scene starts after a long pause, or after a
    /// shorter pause when the picture changes a lot (new costume, lighting, place).
    func computeScenes(fpDir: URL) {
        var names = sceneNames
        var namesChanged = false
        for f in catalog.folders {
            let recs = catalog.records.values.filter { $0.folder == f.name }
                .sorted { ($0.captureDate ?? .distantPast, $0.rel) < ($1.captureDate ?? .distantPast, $1.rel) }
            // 1. Raw segments.
            var segments: [[PhotoRecord]] = []
            var prevDate: Date?
            var prevFP: VNFeaturePrintObservation?
            for r in recs {
                let fp = r.isVideo ? nil : (try? Data(contentsOf: Self.fpURL(fpDir, r.rel))).flatMap(Curator.unarchive)
                var split = segments.isEmpty
                if let pd = prevDate, let d = r.captureDate {
                    let gap = d.timeIntervalSince(pd)
                    var dist: Float = 0
                    if let a = prevFP, let b = fp { try? a.computeDistance(&dist, to: b) }
                    if gap > 150 || (gap > 40 && dist > 0.6) { split = true }
                }
                if split { segments.append([r]) } else { segments[segments.count - 1].append(r) }
                prevDate = r.captureDate ?? prevDate
                if fp != nil { prevFP = fp }
            }
            // 2. Fold tiny segments (stray frames between routines) into the previous one (or the next, at the start).
            var merged: [[PhotoRecord]] = []
            for seg in segments {
                if seg.count < 4, !merged.isEmpty { merged[merged.count - 1] += seg } else { merged.append(seg) }
            }
            if merged.count > 1, merged[0].count < 4 { merged[1] = merged[0] + merged[1]; merged.removeFirst() }
            // 3. Store; scene names no longer match if the numbering changed.
            var changed = false
            for (n, seg) in merged.enumerated() {
                for r in seg where r.scene != n + 1 { catalog.update(r.rel) { $0.scene = n + 1 }; changed = true }
            }
            if changed {
                for k in names.keys where k.hasPrefix(f.name + "#") { names.removeValue(forKey: k) }
                namesChanged = true
            }
        }
        if namesChanged { sceneNames = names }
    }

    /// Optional names for scenes, keyed "folder#scene" (stored in .r5sync/scenes.json).
    var sceneNames: [String: String] {
        get { readNames("scenes.json") }
        set { writeNames("scenes.json", newValue) }
    }

    /// Claude names each scene from its best frame (one request per shoot, ≈ $0.05).
    func nameScenes(folder: String?) async {
        guard let auth = await ClaudeClient.auth() else { say("Add a Claude API key in Settings first"); return }
        let client = ClaudeClient(auth: auth, feature: "scenes", model: ClaudeClient.smallModel)
        let folders = catalog.folders.map(\.name).filter { folder == nil || $0 == folder }
        guard begin("scenes", "Naming scenes…", total: folders.count) else { return }
        var names = sceneNames
        var usd = 0.0
        for f in folders where !cancelRequested {
            job?.current = f
            let byScene = Dictionary(grouping: catalog.records.values.filter { $0.folder == f && $0.scene != nil && !$0.isVideo }, by: { $0.scene! })
            var parts: [ClaudeClient.ImagePart] = []
            for (sc, recs) in byScene.sorted(by: { $0.key < $1.key }) {
                guard let best = recs.filter({ !$0.isHidden }).max(by: { ($0.score ?? 0) < ($1.score ?? 0) }) ?? recs.first,
                      let jpg = ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: best.rel), maxPixel: 384) else { continue }
                parts.append(.init(label: "Scene \(sc) (\(recs.count) photos):", jpeg: jpg))
            }
            guard !parts.isEmpty else { continue }
            let schema: [String: Any] = ["type": "object", "additionalProperties": false, "required": ["scenes"],
                "properties": ["scenes": ["type": "array", "items": ["type": "object", "additionalProperties": false,
                    "required": ["scene", "name"], "properties": ["scene": ["type": "integer"], "name": ["type": "string"]]]]]]
            do {
                let (json, usage) = try await client.structured(
                    system: Self.withHouseStyle("You label sections of a photo shoot for quick navigation. Names are 2–5 words, concrete and distinguishing (costume colors, activity, place), e.g. “Red-and-black solo”, “Parasol group number”, “Warm-up”. No people's names."),
                    images: parts, prompt: "Name each scene.", schema: schema, effort: "low")
                usd += ClaudeClient.usd(usage)
                for s in json["scenes"] as? [[String: Any]] ?? [] {
                    if let n = s["scene"] as? Int, let name = s["name"] as? String { names["\(f)#\(n)"] = name }
                }
            } catch { log?.warn("Naming scenes failed: \(error.localizedDescription)") }
            job?.index += 1
        }
        sceneNames = names
        job?.costUSD = usd
        finish(String(format: "Named scenes (≈ $%.2f)", usd))
    }

    /// Cost estimate for AI curation of a folder (or all).
    func aiCurateEstimate(folder: String?) -> (images: Int, usd: Double) {
        let recs = catalog.records.values.filter { (folder == nil || $0.folder == folder) && !$0.isHidden }
        let n = recs.count
        return (n, ClaudeClient.estimateUSD(images: n, pixelsLongEdge: 768, outputTokensEach: 150)
                   + ClaudeClient.estimateUSD(images: min(40, n / 3), pixelsLongEdge: 512, outputTokensEach: 50))
    }

    /// Claude ranks each burst / near-duplicate group and picks the best of the set.
    func aiCurate(folder: String?) async {
        guard let auth = await ClaudeClient.auth() else { say("Add a Claude API key in Settings to use AI curation"); return }
        let client = ClaudeClient(auth: auth, feature: "curate")
        let root = self.root
        let recs = catalog.records.values.filter { (folder == nil || $0.folder == folder) && !$0.isHidden && $0.groupID != nil }
        let groups = Dictionary(grouping: recs) { "\($0.folder)#\($0.groupID!)" }
        let multi = groups.values.filter { $0.count >= 2 }.map { $0.sorted { ($0.score ?? 0) > ($1.score ?? 0) } }
        guard begin("ai-curate", "Claude is reviewing \(multi.count) group(s) of similar shots…", total: multi.count + 1) else { return }

        let system = Self.withHouseStyle(AISettings.prompt("curate", default: Self.curateSystem))
        let groupSchema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["ranking"],
            "properties": ["ranking": ["type": "array", "items": [
                "type": "object", "additionalProperties": false, "required": ["id", "rank", "keep", "note"],
                "properties": ["id": ["type": "string"], "rank": ["type": "integer"],
                               "keep": ["type": "boolean", "description": "false if the frame has a real defect (missed focus, closed eyes, blur)"],
                               "note": ["type": "string"]]]]],
        ]
        let results = AIResults()
        // Second opinion on auto-hidden frames: rescue intentional motion blur, unique moments, artistic shots.
        let hiddenAuto = catalog.records.values.filter { (folder == nil || $0.folder == folder) && $0.flag == .none && ($0.auto?.hides ?? false) }
            .sorted { $0.rel < $1.rel }
        let rescueSchema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["verdicts"],
            "properties": ["verdicts": ["type": "array", "items": [
                "type": "object", "additionalProperties": false, "required": ["id", "keep", "note"],
                "properties": ["id": ["type": "string"], "keep": ["type": "boolean"], "note": ["type": "string"]]]]],
        ]
        let rescued = RescueBox()
        for chunk in stride(from: 0, to: hiddenAuto.count, by: 8).map({ Array(hiddenAuto[$0..<min($0 + 8, hiddenAuto.count)]) }) where !cancelRequested {
            job?.current = "Second opinion on \(hiddenAuto.count) auto-hidden frame(s)"
            var parts: [ClaudeClient.ImagePart] = []; var ids: [String: String] = [:]
            for (i, r) in chunk.enumerated() {
                let id = "h\(i + 1)"; ids[id] = r.rel
                if let jpg = ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: r.rel), maxPixel: 768) {
                    parts.append(.init(label: "Photo id \(id) — auto-flagged as \(r.auto?.label ?? "?")", jpeg: jpg))
                }
            }
            do {
                let (json, usage) = try await client.structured(
                    system: system, images: parts,
                    prompt: "These frames were automatically hidden as blurry or unusable. For each, decide if a photographer would still keep it (intentional motion blur that conveys movement, a unique moment, an artistic frame). keep=true only when it is genuinely worth keeping.",
                    schema: rescueSchema, effort: "low")
                await results.cost(usage)
                for v in json["verdicts"] as? [[String: Any]] ?? [] {
                    guard let id = v["id"] as? String, let rel = ids[id], v["keep"] as? Bool == true else { continue }
                    await rescued.add(rel, v["note"] as? String ?? "")
                }
            } catch { log?.warn("Library: second-opinion step failed: \(error.localizedDescription)") }
        }
        for (rel, note) in await rescued.items {
            catalog.update(rel) { r in r.auto = .keep; r.ai = AIReview(rank: nil, bestOfSet: false, note: "Rescued: " + note) }
        }

        await forEach(multi, width: 3, name: { "\($0.first!.folder) · \($0.count) similar" }) { group in
            let members = Array(group.prefix(8))
            var parts: [ClaudeClient.ImagePart] = []
            var ids: [String: String] = [:]
            for (i, r) in members.enumerated() {
                let id = "p\(i + 1)"
                ids[id] = r.rel
                if let jpg = ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: r.rel), maxPixel: 768) {
                    parts.append(.init(label: "Photo id \(id) (\(r.exposureSummary ?? ""))", jpeg: jpg))
                }
            }
            let (json, usage) = try await client.structured(
                system: system, images: parts,
                prompt: "These \(parts.count) photos are a burst / near-duplicates of one moment. Rank all of them, 1 = the keeper.",
                schema: groupSchema, effort: "low")
            for item in json["ranking"] as? [[String: Any]] ?? [] {
                guard let id = item["id"] as? String, let rel = ids[id] else { continue }
                await results.add(rel, AIReview(rank: item["rank"] as? Int, bestOfSet: false,
                                                note: item["note"] as? String ?? ""),
                                  keep: item["keep"] as? Bool ?? true)
            }
            await results.cost(usage)
        }
        // Apply group rankings: Claude's #1 becomes the group pick.
        for (rel, review) in await results.reviews {
            catalog.update(rel) { r in
                r.ai = review
                if r.auto != .best || review.rank != 1 {
                    if review.rank == 1 { r.auto = .groupPick } else if r.auto == .groupPick || r.auto == .best { r.auto = .similar }
                }
            }
        }
        job?.costUSD = await results.usd

        // Best of set among group winners + singletons.
        if !cancelRequested {
            job?.current = "Choosing the best of the set"
            let candidates = catalog.records.values
                .filter { (folder == nil || $0.folder == folder) && !$0.isHidden && ($0.auto == .groupPick || $0.auto == .best || $0.auto == .keep) }
                .sorted { ($0.score ?? 0) > ($1.score ?? 0) }.prefix(40)
            var parts: [ClaudeClient.ImagePart] = []
            var ids: [String: String] = [:]
            for (i, r) in candidates.enumerated() {
                let id = "c\(i + 1)"; ids[id] = r.rel
                if let jpg = ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: r.rel), maxPixel: 512) {
                    parts.append(.init(label: "Photo id \(id)", jpeg: jpg))
                }
            }
            let k = min(25, max(3, parts.count / 4))
            let bestSchema: [String: Any] = [
                "type": "object", "additionalProperties": false, "required": ["best"],
                "properties": ["best": ["type": "array", "items": [
                    "type": "object", "additionalProperties": false, "required": ["id", "note"],
                    "properties": ["id": ["type": "string"], "note": ["type": "string"]]]]],
            ]
            do {
                let (json, usage) = try await client.structured(
                    system: system, images: parts,
                    prompt: "These are the strongest frames from each moment of the shoot. Choose the best \(k) — the ones a photographer would deliver or post. Order them best first.",
                    schema: bestSchema, effort: "medium")
                await results.cost(usage)
                let chosen = (json["best"] as? [[String: Any]] ?? []).compactMap { item -> (String, String)? in
                    guard let id = item["id"] as? String, let rel = ids[id] else { return nil }
                    return (rel, item["note"] as? String ?? "")
                }
                let chosenSet = Set(chosen.map(\.0))
                for r in candidates where r.auto == .best && !chosenSet.contains(r.rel) {
                    catalog.update(r.rel) { $0.auto = .groupPick }
                }
                for (rel, note) in chosen {
                    catalog.update(rel) { r in
                        r.auto = .best
                        var review = r.ai ?? AIReview(rank: 1, bestOfSet: true, note: note)
                        review.bestOfSet = true
                        if review.note.isEmpty || r.ai == nil { review.note = note }
                        r.ai = review
                    }
                }
            } catch {
                log?.warn("Library: best-of-set step failed: \(error.localizedDescription)")
            }
            job?.index += 1
        }
        job?.costUSD = await results.usd
        finish(String(format: "AI curation done (≈ $%.2f)", job?.costUSD ?? 0))
    }

    // MARK: Exports (smaller versions)

    func export(rels: [String], options: ExportOptions) async {
        let rels = rels.filter { !Catalog.isVideo($0) }
        let root = self.root
        guard begin("export", "Exporting \(rels.count) photo(s) at \(options.folderName)…", total: rels.count) else { return }
        let made = ResultBox2()
        let edits = Dictionary(uniqueKeysWithValues: rels.map { ($0, options.useEdits ? catalog[$0]?.edits.last(where: { !Catalog.isVideo($0) }) : nil) })
        let customDir = options.destination.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        await forEach(rels, width: options.fromRAW ? 2 : 4, name: { $0 }) { rel in
            let original = root.appendingPathComponent(rel)
            let editURL = edits[rel].flatMap { $0 }.map { root.appendingPathComponent($0) }
            let src = editURL ?? original
            let dir = customDir ?? original.deletingLastPathComponent().appendingPathComponent("Exports/\(options.folderName)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let base = original.deletingPathExtension().lastPathComponent
            let out = dir.appendingPathComponent("\(base).\(options.format.ext)")
            let img = (options.fromRAW && editURL == nil)
                ? try Develop.render(src, recipe: EditRecipe(), maxPixel: options.maxPixel)
                : try Develop.embeddedPreview(src, maxPixel: options.maxPixel)
            try Develop.write(img, to: out, format: options.format, quality: options.quality, metadataFrom: src)
            await made.add(rel, String(out.path.dropFirst(root.path.count + 1)))
        }
        for (rel, outRel) in await made.items {
            catalog.update(rel) { r in if !r.exports.contains(outRel) { r.exports.append(outRel) } }
        }
        finish("Exported \((job?.index ?? 0) - (job?.failed ?? 0)) photo(s) to \(options.destination ?? "Exports/\(options.folderName)")")
    }

    // MARK: AI edits

    func aiEditEstimate(count: Int, economy: Bool = false) -> Double {
        ClaudeClient.estimateUSD(images: count, pixelsLongEdge: 1568, outputTokensEach: 700, batch: economy)
    }

    nonisolated static let curateSystem = """
    You are a professional photo editor culling a photographer's shoot. You see camera JPEG previews of RAW files. \
    Judge like a picky pro: critical focus on the subject (eyes for people and animals), motion blur, expression and \
    closed eyes, gesture and timing, composition and distracting elements. Exposure can be fixed later from the RAW, \
    so weigh it lightly unless it is extreme. Notes are short and concrete (max 15 words).
    """

    static func withHouseStyle(_ system: String) -> String {
        let h = AISettings.houseStyle.trimmingCharacters(in: .whitespacesAndNewlines)
        return h.isEmpty ? system : system + "\n\nThe photographer's own guidance (always follow it): " + h
    }

    nonisolated static let editSystem = """
    You are an expert photo retoucher developing RAW files. You receive the camera's JPEG rendering of a RAW photo and \
    return adjustments for a RAW development pipeline, relative to what you see (0 = no change). Ranges: exposure EV \
    −3…3; temperature Kelvin shift −3000…3000 (positive warmer); tint −100…100 (positive magenta); contrast, highlights, \
    shadows, whites, blacks, vibrance, saturation −100…100 (highlights negative recovers bright areas, shadows positive \
    lifts dark areas); clarity, sharpening, noiseReduction, vignette 0…100; straighten degrees −15…15 (positive rotates \
    counter-clockwise; use it only to level a visibly tilted horizon or architecture); crop x, y, width, height as fractions \
    of the frame with origin at top-left — use {0,0,1,1} for no crop, crop only when it clearly helps or is requested, and \
    keep the original aspect ratio unless asked otherwise. Local adjustments use an automatic subject mask (people and \
    foreground objects): subjectExposure and backgroundExposure EV −2…2, backgroundSaturation −100…100, backgroundBlur \
    0…100, backgroundNoiseReduction 0…100 (clean a noisy dark crowd without softening the subject) — use them to make \
    the subject pop against a dark or busy background, not as a substitute for global edits. skinSmoothing 0…100 softens \
    skin on detected faces; keep it subtle (≤ 30) and use it only for close portraits. \
    Lens distortion and vignetting are corrected automatically. The RAW holds about 2 stops more highlight and shadow detail \
    than the preview. Be tasteful and natural; never overcook. Summarize what you changed in one sentence.
    """

    nonisolated static var editSchema: [String: Any] {
        let num: [String: Any] = ["type": "number"]
        let keys = ["exposure", "temperature", "tint", "contrast", "highlights", "shadows", "whites", "blacks", "vibrance",
                    "saturation", "clarity", "sharpening", "noiseReduction", "vignette", "straighten",
                    "subjectExposure", "backgroundExposure", "backgroundSaturation", "backgroundBlur",
                    "backgroundNoiseReduction", "skinSmoothing"]
        var props: [String: Any] = Dictionary(uniqueKeysWithValues: keys.map { ($0, num) })
        props["crop"] = ["type": "object", "additionalProperties": false, "required": ["x", "y", "width", "height"],
                         "properties": ["x": num, "y": num, "width": num, "height": num]]
        props["summary"] = ["type": "string"]
        return ["type": "object", "additionalProperties": false, "required": keys + ["crop", "summary"], "properties": props]
    }

    /// Asks Claude for a recipe per photo and renders a NEW full-quality copy into <day>/Edits/. Originals are untouched.
    func aiEdit(rels allRels: [String], options: AIEditOptions) async {
        let rels = allRels.filter { !Catalog.isVideo($0) }
        guard !rels.isEmpty else { say("AI edits work on photos; trim videos in the viewer"); return }
        guard let auth = await ClaudeClient.auth() else { say("Add a Claude API key in Settings to use AI edits"); return }
        let client = ClaudeClient(auth: auth, feature: "edit")
        let root = self.root
        await buildThumbnails(rels: rels)
        let preset = options.preset.flatMap(AISettings.preset(named:))
        if let saved = preset?.recipe, options.instruction.trimmingCharacters(in: .whitespaces).isEmpty {
            // A saved look: render it directly (free), keeping each photo's own framing.
            await applyRecipe(saved, to: rels, source: "preset: \(preset!.name)")
            return
        }
        let instruction = [preset?.instruction, options.instruction]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .joined(separator: " ")
        let refRel = options.referencePath ?? preset?.referencePath
        if let refRel { await buildThumbnails(rels: [refRel]) }
        guard begin("ai-edit", "AI editing \(rels.count) photo(s)…", total: rels.count) else { return }
        let refJPEG = refRel.flatMap { ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: $0), maxPixel: 1024) }
        let system = Self.withHouseStyle(AISettings.prompt("edit", default: Self.editSystem))
        let made = ResultBox2()
        let costs = AIResults()
        let metas = Dictionary(uniqueKeysWithValues: rels.map { ($0, catalog[$0]?.exposureSummary ?? "") })
        let count = rels.count
        @Sendable func request(_ rel: String) throws -> [String: Any] {
            guard let jpg = ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: rel), maxPixel: 1568, quality: 0.85) else {
                throw SyncError("No preview")
            }
            var prompt = instruction.isEmpty
                ? "Develop this photo so it looks its best: natural, balanced, true to the scene."
                : "Edit request: \(instruction)"
            if let m = metas[rel], !m.isEmpty { prompt += "\nCamera settings: \(m)." }
            if refJPEG != nil {
                prompt += "\nMatch the color grade, white balance, contrast and mood of the REFERENCE photo as closely as the adjustments allow (subject and framing will differ)."
            }
            if options.consistentLook && count > 1 {
                prompt += "\nThis is one of \(count) photos from the same shoot being edited together; aim for a consistent look across them."
            }
            var images: [ClaudeClient.ImagePart] = []
            if let refJPEG { images.append(.init(label: "REFERENCE photo (the look to match):", jpeg: refJPEG)) }
            images.append(.init(label: "Photo to edit:", jpeg: jpg))
            return client.structuredBody(system: system, images: images, prompt: prompt, schema: Self.editSchema, effort: "medium")
        }
        let model = client.effectiveModel
        @Sendable func render(_ rel: String, _ json: [String: Any]) async throws {
            let data = try JSONSerialization.data(withJSONObject: json)
            let recipe = try JSONDecoder().decode(EditRecipe.self, from: data).clamped()
            let summary = json["summary"] as? String ?? ""
            let src = root.appendingPathComponent(rel)
            let dir = src.deletingLastPathComponent().appendingPathComponent("Edits", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let base = src.deletingPathExtension().lastPathComponent
            let out = Develop.nextFreeURL(dir: dir, base: base, suffix: "ai", ext: options.format.ext)
            let img = try Develop.render(src, recipe: recipe, maxPixel: options.maxPixel)
            try Develop.write(img, to: out, format: options.format, quality: options.quality, metadataFrom: src)
            // Recipe sidecar: what was asked, what Claude chose — so the edit can be inspected or re-rendered.
            let sidecar: [String: Any] = ["original": rel, "instruction": instruction, "model": model,
                                          "preset": options.preset ?? NSNull(), "reference": refRel ?? NSNull(),
                                          "summary": summary, "recipe": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe))) ?? [:],
                                          "economy": options.economy,
                                          "created": ISO8601DateFormatter().string(from: Date())]
            let sidecarURL = out.deletingPathExtension().appendingPathExtension("json")
            try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys]).write(to: sidecarURL)
            await made.add(rel, String(out.path.dropFirst(root.path.count + 1)))
        }

        if options.economy {
            // Half price: send everything as one Message Batch, then render as results arrive.
            job?.current = "Preparing batch…"
            var reqs: [(id: String, body: [String: Any])] = []
            var idToRel: [String: String] = [:]
            for (n, rel) in rels.enumerated() {
                if let b = try? request(rel) { reqs.append(("p\(n)", b)); idToRel["p\(n)"] = rel } else { job?.failed += 1 }
            }
            let token = cancelToken
            do {
                let results = try await client.batch(reqs, progress: { done, total in
                    await MainActor.run { self.job?.current = "Claude batch: \(done) of \(total) done (checks every 20 s)" }
                }, isCancelled: { token.cancelled })
                for (id, r) in results { if case .success(let m) = r { await costs.addUSD(ClaudeClient.usd(ClaudeClient.usage(m, batch: true))) } else { _ = id } }
                let answers: [(String, Result<[String: Any], SyncError>)] = results.compactMap { id, r in idToRel[id].map { ($0, r) } }
                await forEach(answers.map { AnswerBox(rel: $0.0, result: $0.1) }, width: 2, name: { $0.rel }) { a in
                    switch a.result {
                    case .success(let msg): try await render(a.rel, try ClaudeClient.structuredJSON(msg))
                    case .failure(let e): throw e
                    }
                }
            } catch {
                say("AI edit batch failed: \(error.localizedDescription)")
            }
        } else {
            await forEach(rels, width: 2, name: { $0 }) { rel in
                let obj = try await client.post(try request(rel))
                await costs.cost(ClaudeClient.usage(obj))
                try await render(rel, try ClaudeClient.structuredJSON(obj))
            }
        }
        for (rel, outRel) in await made.items { catalog.update(rel) { $0.edits.append(outRel) } }
        job?.costUSD = await costs.usd
        finish(String(format: "AI edited %d photo(s) → Edits/ (≈ $%.2f%@)", (job?.index ?? 0) - (job?.failed ?? 0), job?.costUSD ?? 0,
                      options.economy ? ", batch price" : ""))
    }

    /// Edit settings copied from one photo, ready to paste onto others (⇧⌘C / ⇧⌘V).
    @Published var copiedRecipe: EditRecipe?

    /// Reads the recipe saved next to an edited copy (Edits/NAME.json).
    func recipe(forEdit editRel: String) -> EditRecipe? {
        let url = root.appendingPathComponent(editRel).deletingPathExtension().appendingPathExtension("json")
        guard let d = try? Data(contentsOf: url),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              o["kind"] as? String != "enhance",
              let r = o["recipe"], let rd = try? JSONSerialization.data(withJSONObject: r) else { return nil }
        return try? JSONDecoder().decode(EditRecipe.self, from: rd)
    }

    /// Renders one recipe onto many photos (free, no Claude). Crop and straighten are left out unless asked,
    /// because they belong to the photo they were made for.
    func applyRecipe(_ recipe: EditRecipe, to allRels: [String], includeGeometry: Bool = false, source: String? = nil) async {
        let rels = allRels.filter { !Catalog.isVideo($0) }
        guard !rels.isEmpty else { return }
        let r = includeGeometry ? recipe.clamped() : recipe.withoutGeometry.clamped()
        guard begin("paste", "Applying edit settings to \(rels.count) photo(s)…", total: rels.count) else { return }
        let root = self.root
        let made = ResultBox2()
        await forEach(rels, width: 2, name: { $0 }) { rel in
            let src = root.appendingPathComponent(rel)
            let dir = src.deletingLastPathComponent().appendingPathComponent("Edits", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = Develop.nextFreeURL(dir: dir, base: src.deletingPathExtension().lastPathComponent, suffix: "edit", ext: "jpg")
            let img = try Develop.render(src, recipe: r, maxPixel: nil)
            try Develop.write(img, to: out, format: .jpeg, quality: 0.9, metadataFrom: src)
            let sidecar: [String: Any] = ["original": rel, "pasted_from": source ?? NSNull(),
                                          "recipe": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(r))) ?? [:],
                                          "created": ISO8601DateFormatter().string(from: Date())]
            try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys])
                .write(to: out.deletingPathExtension().appendingPathExtension("json"))
            await made.add(rel, String(out.path.dropFirst(root.path.count + 1)))
        }
        for (rel, outRel) in await made.items { catalog.update(rel) { $0.edits.append(outRel) } }
        finish("Applied edit settings to \((job?.index ?? 0) - (job?.failed ?? 0)) photo(s) → Edits/ (free)")
    }

    /// Re-renders an existing AI edit with a (possibly tweaked) recipe into another new copy.
    func rerender(original rel: String, recipe: EditRecipe, format: OutputFormat = .jpeg) async throws -> String {
        let root = self.root
        let src = root.appendingPathComponent(rel)
        let dir = src.deletingLastPathComponent().appendingPathComponent("Edits", isDirectory: true)
        let base = src.deletingPathExtension().lastPathComponent
        let out = Develop.nextFreeURL(dir: dir, base: base, suffix: "edit", ext: format.ext)
        try await Task.detached {
            let img = try Develop.render(src, recipe: recipe, maxPixel: nil)
            try Develop.write(img, to: out, format: format, quality: 0.9, metadataFrom: src)
        }.value
        let outRel = String(out.path.dropFirst(root.path.count + 1))
        catalog.update(rel) { $0.edits.append(outRel) }
        catalog.save(); revision += 1
        return outRel
    }

    // MARK: Sharing

    /// The version to share: the newest edit if there is one, otherwise the original.
    func shareURL(_ rel: String) -> URL {
        if let e = catalog[rel]?.edits.last { return root.appendingPathComponent(e) }
        return root.appendingPathComponent(rel)
    }

    /// Adds photos to an album in Apple Photos (created if needed). Uses edits when they exist.
    func addToPhotosAlbum(rels: [String], album: String) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            say("Photos access was denied. Allow it in System Settings → Privacy & Security → Photos."); return
        }
        let urls = rels.map(shareURL)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let fetch = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
                var existing: PHAssetCollection?
                fetch.enumerateObjects { c, _, stop in if c.localizedTitle == album { existing = c; stop.pointee = true } }
                let albumReq = existing.flatMap { PHAssetCollectionChangeRequest(for: $0) }
                    ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: album)
                var placeholders: [PHObjectPlaceholder] = []
                for u in urls {
                    let req = PHAssetCreationRequest.forAsset()
                    let opts = PHAssetResourceCreationOptions(); opts.shouldMoveFile = false
                    let type: PHAssetResourceType = Catalog.isVideo(u.lastPathComponent) ? .video : .photo
                    req.addResource(with: type, fileURL: u, options: opts)
                    if let p = req.placeholderForCreatedAsset { placeholders.append(p) }
                }
                albumReq.addAssets(placeholders as NSArray)
            }
            say("Added \(urls.count) to the Photos album “\(album)”")
        } catch {
            say("Couldn't add to Photos: \(error.localizedDescription)")
        }
    }

    // MARK: People

    /// The photos the person-search is showing (anchor first), or nil.
    @Published var personMatches: (anchor: String, label: String, rels: [String])?

    /// Indexes faces in thumbnails not seen yet (free, on this Mac).
    func indexFaces() async -> FaceIndex {
        var idx = FaceIndex.load(catalog.metaDir)
        let todo = catalog.records.values.filter { !$0.isVideo && !idx.indexed.contains($0.rel) }.map(\.rel).sorted()
        guard !todo.isEmpty else { return idx }
        guard begin("faces", "Finding faces in \(todo.count) photo(s)…", total: todo.count) else { return idx }
        for (i, rel) in todo.enumerated() {
            if cancelRequested { break }
            job?.index = i + 1; job?.current = rel
            let t = previewURL(rel)
            let thumb = FileManager.default.fileExists(atPath: t.path) ? t : thumbURL(rel)
            let found = await Task.detached { FaceIndex.detect(thumbnail: thumb) }.value
            for f in found {
                idx.faces.append(.init(rel: rel, box: [f.box.minX, f.box.minY, f.box.width, f.box.height], print: f.print))
            }
            idx.indexed.insert(rel)
            if i % 50 == 49 { idx.save(catalog.metaDir) }
        }
        idx.save(catalog.metaDir)
        finish("Found \(idx.faces.count) faces in \(idx.indexed.count) photos")
        return idx
    }

    /// Shows photos of the same person as the largest face in `rel` (or face number `faceIndex`).
    func findPerson(in rel: String, faceIndex: Int? = nil) async -> [String] {
        let idx = await indexFaces()
        let mine = idx.faces.filter { $0.rel == rel }.sorted { $0.box[2] * $0.box[3] > $1.box[2] * $1.box[3] }
        guard !mine.isEmpty else { say("No face found in \((rel as NSString).lastPathComponent)"); return [] }
        let face = mine[min(faceIndex ?? 0, mine.count - 1)]
        var rels = idx.similar(to: face).map(\.rel)
        rels.removeAll { $0 == rel }; rels.insert(rel, at: 0)
        let name = idx.names["\(rel)#\(faceIndex ?? 0)"]
        personMatches = (rel, name ?? "this person", rels)
        say("\(rels.count) photos look like \(name ?? "this person")")
        return rels
    }

    func namePerson(in rel: String, name: String, faceIndex: Int = 0) {
        var idx = FaceIndex.load(catalog.metaDir)
        idx.names["\(rel)#\(faceIndex)"] = name
        idx.save(catalog.metaDir)
        if personMatches?.anchor == rel { personMatches?.label = name }
    }

    /// Uploads photos (their newest edit when they have one; RAWs as full-size JPEG) to a Google Photos album.
    func uploadToGooglePhotos(rels: [String], album: String) async {
        let g = GooglePhotos.shared
        guard g.isConfigured, g.signedIn else { say("Set up Google Photos in Settings → Sharing first"); return }
        guard begin("google-photos", "Uploading \(rels.count) to Google Photos “\(album)”…", total: rels.count) else { return }
        let files = rels.map { (url: shareURL($0), description: catalog[$0]?.caption) }
        do {
            let n = try await g.upload(files, album: album) { [weak self] done, _ in self?.job?.index = done; self?.job?.current = "\(done) uploaded" }
            let link = g.albumURLs[album].map { " · open it and tap Share for a link: \($0)" } ?? ""
            finish("Added \(n) photo(s) to the Google Photos album “\(album)”" + link)
        } catch {
            job?.failed = rels.count - (job?.index ?? 0)
            finish("Google Photos upload stopped: \(error.localizedDescription)")
        }
    }

    /// Copies photos into <NAS>/Albums/<name>/ (edits when they exist). Never deletes anything.
    func copyToNASAlbum(rels: [String], album: String) async {
        guard let target = log?.nasTarget else { say("Set up a NAS on the Import page first"); return }
        let root: URL
        do { root = try await target.resolveFolder(allowUI: true) } catch { say("NAS not reachable: \(error.localizedDescription)"); return }
        let safe = album.replacingOccurrences(of: "/", with: "-")
        let dir = root.appendingPathComponent("Albums", isDirectory: true).appendingPathComponent(safe, isDirectory: true)
        guard begin("share", "Copying \(rels.count) to NAS album “\(safe)”…", total: rels.count) else { return }
        let sources = rels.map(shareURL)
        await forEach(sources, width: 2, name: { $0.lastPathComponent }) { src in
            let fm = FileManager.default
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dst = dir.appendingPathComponent(src.lastPathComponent)
            let size = (try? fm.attributesOfItem(atPath: src.path)[.size] as? Int) ?? -1
            if let have = try? fm.attributesOfItem(atPath: dst.path)[.size] as? Int, have == size { return }
            let tmp = dir.appendingPathComponent(".r5sync-partial-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try fm.copyItem(at: src, to: tmp)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.moveItem(at: tmp, to: dst)
        }
        finish("Copied \((job?.index ?? 0) - (job?.failed ?? 0)) to NAS album “\(safe)”")
    }

    // MARK: Video

    /// Saves a trimmed copy of a clip into <day>/Edits/ without re-encoding.
    func trimVideo(rel: String, start: CMTime, end: CMTime) async {
        let src = root.appendingPathComponent(rel)
        let dir = src.deletingLastPathComponent().appendingPathComponent("Edits", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = Develop.nextFreeURL(dir: dir, base: src.deletingPathExtension().lastPathComponent, suffix: "trim", ext: "mov")
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: src), presetName: AVAssetExportPresetPassthrough) else {
            say("Can't trim this clip"); return
        }
        session.outputURL = out
        session.outputFileType = .mov
        session.timeRange = CMTimeRange(start: start, end: end)
        say("Trimming \(src.lastPathComponent)…")
        await session.export()
        if session.status == .completed {
            let outRel = String(out.path.dropFirst(root.path.count + 1))
            catalog.update(rel) { $0.edits.append(outRel) }
            catalog.save(); revision += 1
            say("Saved trimmed copy: \(outRel)")
        } else {
            say("Trim failed: \(session.error?.localizedDescription ?? "unknown error")")
        }
    }

    // MARK: AI captions & keywords

    func describe(rels: [String]) async {
        guard let auth = await ClaudeClient.auth() else { say("Add a Claude API key in Settings to use AI captions"); return }
        let client = ClaudeClient(auth: auth, feature: "captions", model: ClaudeClient.smallModel)
        let root = self.root
        await buildThumbnails(rels: rels)
        guard begin("describe", "Writing captions & keywords for \(rels.count) photo(s)…", total: rels.count) else { return }
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["caption", "keywords"],
            "properties": ["caption": ["type": "string"], "keywords": ["type": "array", "items": ["type": "string"]]],
        ]
        let system = Self.withHouseStyle("You write concise, factual photo captions (one sentence) and 5–12 lowercase search keywords (subjects, activity, setting, colors, mood). No guessing names.")
        let out = DescribeBox(); let costs = AIResults()
        await forEach(rels, width: 4, name: { $0 }) { rel in
            guard let jpg = ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: rel), maxPixel: 768) else { throw SyncError("No preview") }
            let (json, usage) = try await client.structured(system: system, images: [.init(label: "Photo:", jpeg: jpg)],
                                                            prompt: "Caption and keywords for this photo.", schema: schema, effort: "low")
            await costs.cost(usage)
            await out.add(rel, json["caption"] as? String ?? "", json["keywords"] as? [String] ?? [])
        }
        for (rel, cap, kw) in await out.items { catalog.update(rel) { $0.caption = cap; $0.keywords = kw } }
        job?.costUSD = await costs.usd
        finish(String(format: "Captioned %d photo(s) (≈ $%.2f)", (job?.index ?? 0) - (job?.failed ?? 0), job?.costUSD ?? 0))
    }

    /// Text search over names, AI captions/keywords/notes, on-device tags, verdicts and dates.
    func search(_ query: String, folder: String? = nil, filter: LibraryFilter = .all) -> [PhotoRecord] {
        memoized("s|\(folder ?? "*")|\(filter.rawValue)|\(query)") { searchUncached(query, folder: folder, filter: filter) }
    }

    private func searchUncached(_ query: String, folder: String?, filter: LibraryFilter) -> [PhotoRecord] {
        let terms = query.lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let pool = filter == .hidden ? records(folder: folder, filter: .hidden)
                                     : records(folder: folder, filter: filter) + (filter == .all ? records(folder: folder, filter: .hidden) : [])
        guard !terms.isEmpty else { return pool }
        return pool.filter { r in
            var fields: [String] = [r.name, r.caption ?? "", r.ai?.note ?? ""]
            fields.append(r.auto?.label ?? "")
            fields.append(r.auto?.rawValue ?? "")
            fields.append(r.exposureSummary ?? "")
            fields.append(r.lens ?? "")
            fields.append(contentsOf: r.keywords ?? [])
            fields.append(contentsOf: r.analysis?.tags ?? [])
            let hay = fields.joined(separator: " ").lowercased()
            return terms.allSatisfy { hay.contains($0) }
        }
    }

    // MARK: Lightroom / Capture One sidecars

    /// Writes XMP sidecars (name.xmp) with star ratings: your own stars if set, otherwise best 5, pick 4, keep 3,
    /// similar 2; hidden = rejected (−1).
    func writeXMP(folder: String?) async {
        let recs = catalog.records.values.filter { folder == nil || $0.folder == folder }
        guard begin("xmp", "Writing ratings to \(recs.count) XMP sidecar(s)…", total: recs.count) else { return }
        let root = self.root
        await forEach(Array(recs), width: 4, name: \.rel) { r in
            let rating: Int
            if r.isHidden { rating = -1 } else if let mine = r.rating { rating = mine }
            else if r.isBest { rating = 5 } else if r.isPick { rating = 4 }
            else if r.auto == .similar { rating = 2 } else { rating = 3 }
            let label = r.isBest ? "Green" : (r.isHidden ? "Red" : "")
            func esc(_ t: String) -> String {
                t.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\"", with: "&quot;")
            }
            var body = ""
            if let c = r.caption, !c.isEmpty {
                body += "<dc:description><rdf:Alt><rdf:li xml:lang=\"x-default\">\(esc(c))</rdf:li></rdf:Alt></dc:description>"
            }
            let kws = (r.keywords ?? [])
            if !kws.isEmpty {
                body += "<dc:subject><rdf:Bag>" + kws.map { "<rdf:li>\(esc($0))</rdf:li>" }.joined() + "</rdf:Bag></dc:subject>"
            }
            let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="R5 Sync">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmp:Rating="\(rating)"\(label.isEmpty ? "" : " xmp:Label=\"\(label)\"")>\(body)</rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>
            """
            let url = root.appendingPathComponent(r.rel).deletingPathExtension().appendingPathExtension("xmp")
            try xmp.write(to: url, atomically: true, encoding: .utf8)
        }
        finish("Wrote XMP ratings (Lightroom/Capture One will pick them up on import or ‘Read metadata from file’)")
    }

    // MARK: JSON

    func recordJSON(_ r: PhotoRecord) -> [String: Any] {
        var j: [String: Any] = ["path": r.rel, "name": r.name, "folder": r.folder, "size": r.size,
                                "flag": r.flag.rawValue, "rating": r.rating ?? 0, "hidden": r.isHidden, "pick": r.isPick, "best": r.isBest,
                                "edits": r.edits, "exports": r.exports,
                                "thumbnail": ThumbnailCache.exists(root: root, rel: r.rel) ? thumbURL(r.rel).path : NSNull()]
        if let d = r.captureDate { j["captured"] = ISO8601DateFormatter().string(from: d) }
        if let s = r.exposureSummary { j["exposure"] = s }
        if let a = r.auto { j["auto"] = a.rawValue; j["auto_label"] = a.label }
        if let s = r.score { j["score"] = s }
        if let g = r.groupID { j["group"] = g }
        if let c = r.caption { j["caption"] = c }
        if let k = r.keywords { j["keywords"] = k }
        if let t = r.analysis?.tags { j["tags"] = t }
        if let sc = r.scene { j["scene"] = sc }
        if let ai = r.ai { j["ai"] = ["rank": ai.rank ?? NSNull(), "best_of_set": ai.bestOfSet, "note": ai.note] }
        if let a = r.analysis {
            j["analysis"] = ["sharpness": (a.focusSharpness * 100).rounded() / 100, "aesthetic": a.aesthetic ?? NSNull(),
                             "faces": a.faceCount, "face_quality": a.faceQuality ?? NSNull(),
                             "clipped_highlights": (a.clippedHighlights * 1000).rounded() / 1000]
        }
        return j
    }

    func summaryJSON() -> [String: Any] {
        let recs = Array(catalog.records.values)
        return ["root": root.path, "photos": recs.count,
                "thumbnails": memoized("thumbCount") { recs.filter { ThumbnailCache.exists(root: root, rel: $0.rel) }.count },
                "analyzed": recs.filter { $0.analysis != nil }.count,
                "best": recs.filter(\.isBest).count, "picks": recs.filter { $0.isPick && !$0.isHidden }.count,
                "hidden": recs.filter(\.isHidden).count, "edited": recs.filter { !$0.edits.isEmpty }.count,
                "folders": catalog.folders.map { ["name": $0.name, "photos": $0.count] },
                "job": job?.json ?? NSNull(), "last_job": lastJob?.json ?? NSNull(),
                "ai_configured": ClaudeClient.isConfigured, "message": lastMessage ?? NSNull(),
                "settings": ["auto_thumbnails": autoThumbnails, "auto_curate": autoCurate, "auto_ai_curate": autoAICurate]]
    }
}

// Small actors to collect results from concurrent work.
actor DescribeBox {
    private var list: [(String, String, [String])] = []
    func add(_ a: String, _ b: String, _ c: [String]) { list.append((a, b, c)) }
    var items: [(String, String, [String])] { list }
}
actor ResultBox {
    private var dict: [String: PhotoAnalysis] = [:]
    func set(_ k: String, _ v: PhotoAnalysis) { dict[k] = v }
    var all: [String: PhotoAnalysis] { dict }
}
actor RescueBox {
    private var list: [(String, String)] = []
    func add(_ a: String, _ b: String) { list.append((a, b)) }
    var items: [(String, String)] { list }
}
actor ResultBox2 {
    private var list: [(String, String)] = []
    func add(_ a: String, _ b: String) { list.append((a, b)) }
    var items: [(String, String)] { list }
}
actor AIResults {
    private var dict: [String: AIReview] = [:]
    private var total = 0.0
    func add(_ rel: String, _ r: AIReview, keep: Bool) { dict[rel] = r }
    func cost(_ u: ClaudeClient.Usage) { total += ClaudeClient.usd(u) }
    func addUSD(_ v: Double) { total += v }
    var reviews: [String: AIReview] { dict }
    var usd: Double { total }
}

final class CancelToken: @unchecked Sendable { var cancelled = false }
struct AnswerBox: @unchecked Sendable { let rel: String; let result: Result<[String: Any], SyncError> }
