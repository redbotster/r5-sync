import AVFoundation
import Foundation

/// User flag (always wins over the automatic verdict).
enum UserFlag: String, Codable { case none, pick, hidden }

/// What auto-curation decided.
enum AutoVerdict: String, Codable {
    case best          // one of the strongest frames in the whole set
    case groupPick     // best frame of a burst / near-duplicate group
    case similar       // a weaker near-duplicate of a group pick
    case keep          // fine, nothing special
    case blurry        // subject is out of focus / motion blur
    case badExposure   // essentially black or blown out — not recoverable
    case utility       // screenshot, document, lens-cap shot…

    var hides: Bool { self == .blurry || self == .badExposure || self == .utility }
    var label: String {
        switch self {
        case .best: return "Best of set"
        case .groupPick: return "Pick of group"
        case .similar: return "Similar to a better shot"
        case .keep: return "Keep"
        case .blurry: return "Blurry"
        case .badExposure: return "Unrecoverable exposure"
        case .utility: return "Not a photo (utility)"
        }
    }
}

/// Local, on-device measurements (Vision + pixel statistics on the cached preview).
struct PhotoAnalysis: Codable {
    static let currentVersion = 3
    var version: Int? = nil        // analyses older than currentVersion are redone
    var sharpness: Double          // log Laplacian variance over the whole frame
    var focusSharpness: Double     // same, over the subject (faces / salient region)
    var meanLuma: Double           // 0…1
    var clippedHighlights: Double  // fraction of pixels ≥ 250/255
    var crushedShadows: Double     // fraction of pixels ≤ 4/255
    var aesthetic: Double?         // Vision overall score, −1…1
    var isUtility: Bool
    var faceCount: Int
    var faceQuality: Double?       // Vision face capture quality, 0…1 (mean)
    var tags: [String]? = nil      // on-device scene labels (Vision), for search
}

/// Claude's opinion, when AI curation has been run.
struct AIReview: Codable {
    var rank: Int?                 // 1 = best within its group
    var bestOfSet: Bool
    var note: String
}

struct PhotoRecord: Codable, Identifiable {
    var rel: String                // path relative to the library root, e.g. "2026-12-12/4P0A6100.CR3"
    var size: Int64
    var captureDate: Date?
    var camera: String?
    var lens: String?
    var exposureSummary: String?   // "1/1000 s · f/2.8 · ISO 400 · 85 mm"
    var analysis: PhotoAnalysis?
    var score: Double?             // 0…100 combined quality score
    var groupID: Int?
    var scene: Int?                // scene / routine number within the shoot (time gap + visual change)
    var auto: AutoVerdict?
    var ai: AIReview?
    var flag: UserFlag = .none
    var rating: Int?               // your stars, 1…5 (nil = unrated)
    var caption: String?           // AI description
    var keywords: [String]? = nil  // AI keywords
    var edits: [String] = []       // rel paths of AI-edited copies
    var exports: [String] = []     // rel paths of resized copies

    var id: String { rel }
    var name: String { (rel as NSString).lastPathComponent }
    var isVideo: Bool { Catalog.isVideo(rel) }
    var folder: String { (rel as NSString).deletingLastPathComponent }

    var isHidden: Bool { flag == .hidden || (flag == .none && (auto?.hides ?? false)) }
    var isPick: Bool {
        flag == .pick || (flag == .none && (auto == .best || auto == .groupPick || ai?.bestOfSet == true))
    }
    var isBest: Bool { flag != .hidden && (auto == .best || ai?.bestOfSet == true) }
}

enum LibraryFilter: String, CaseIterable, Identifiable, Codable {
    case all, best, picks, hidden, edited, videos
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "All (visible)"
        case .best: return "Best of set"
        case .picks: return "Picks"
        case .hidden: return "Hidden"
        case .edited: return "AI edited"
        case .videos: return "Videos"
        }
    }
    func matches(_ r: PhotoRecord) -> Bool {
        switch self {
        case .all: return !r.isHidden
        case .best: return r.isBest
        case .picks: return r.isPick && !r.isHidden
        case .hidden: return r.isHidden
        case .edited: return !r.edits.isEmpty
        case .videos: return r.isVideo
        }
    }
}

/// Persistent per-library state, stored in <library>/.r5sync/catalog.sqlite (one row per photo;
/// older libraries' catalog.json is migrated on first open and kept as catalog-v1.json).
/// Everything here is derived or a user flag; originals are never modified.
final class Catalog {
    let root: URL
    private(set) var records: [String: PhotoRecord] = [:]
    private var dirty = false { didSet { if dirty { generation &+= 1 } } }
    private var changed: Set<String> = []
    private var removed: Set<String> = []
    private let store: CatalogStore?
    /// Bumps on every change to the records, so callers can cache derived lists safely.
    private(set) var generation = 0

    static let photoExtensions: Set<String> = ["cr3", "cr2", "dng", "jpg", "jpeg", "heic", "hif", "heif", "png", "tif", "tiff"]
    static let rawExtensions: Set<String> = ["cr3", "cr2", "dng"]
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    static func isVideo(_ rel: String) -> Bool { videoExtensions.contains((rel as NSString).pathExtension.lowercased()) }
    /// Folders inside a day folder that hold derived files, not originals.
    /// Folders holding copies made by R5 Sync (compared case-insensitively); they're not shoots.
    static let derivedFolders: Set<String> = ["edits", "exports", "albums", "#recycle", "@eadir"]

    var metaDir: URL { Catalog.metaDir(for: root) }

    /// Where a library keeps its catalog, thumbnails and previews: inside the library on local disks, but on this
    /// Mac (~/Library/Caches/R5Sync/…) for a library on a network share, so browsing the NAS stays fast.
    nonisolated(unsafe) private static var metaCache: [String: URL] = [:]
    private static let metaLock = NSLock()
    static func metaDir(for root: URL) -> URL {
        let r = root.standardizedFileURL
        metaLock.lock(); defer { metaLock.unlock() }
        if let m = metaCache[r.path] { return m }
        let m = computeMetaDir(r)
        metaCache[r.path] = m
        return m
    }
    private static func computeMetaDir(_ r: URL) -> URL {
        if let v = try? r.resourceValues(forKeys: [.volumeIsLocalKey]), v.volumeIsLocal == false {
            let name = r.pathComponents.dropFirst().joined(separator: "_").replacingOccurrences(of: " ", with: "-")
            return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("R5Sync/libraries/\(name)", isDirectory: true)
        }
        return r.appendingPathComponent(".r5sync", isDirectory: true)
    }
    var fileURL: URL { metaDir.appendingPathComponent("catalog.json") }

    init(root: URL) {
        self.root = root
        store = CatalogStore(directory: Catalog.metaDir(for: root))
        load()
    }

    func load() {
        Self.flush()
        if let store, !store.isEmpty {
            setAll(store.loadAll())
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let list = try? dec.decode([PhotoRecord].self, from: data) else { return }
        setAll(list)
        // One-time move to SQLite; the JSON stays behind as a backup.
        if let store, store.write(upserts: list, deletes: []) {
            try? FileManager.default.moveItem(at: fileURL, to: metaDir.appendingPathComponent("catalog-v1.json"))
        }
    }

    private func setAll(_ list: [PhotoRecord]) {
        records = Dictionary(list.map { ($0.rel, $0) }, uniquingKeysWith: { a, _ in a })
        generation &+= 1
    }

    /// Writes happen in the background, in order, so flagging photos never waits on the disk (or the NAS).
    private static let writer = DispatchQueue(label: "local.r5sync.catalog-writer", qos: .utility)

    func save() {
        guard dirty else { return }
        dirty = false
        if let store {
            let upserts = changed.compactMap { records[$0] }, deletes = Array(removed.subtracting(changed))
            changed.removeAll(); removed.removeAll()
            Self.writer.async { store.write(upserts: upserts, deletes: deletes) }
            return
        }
        let snapshot = records, dir = metaDir, url = fileURL
        Self.writer.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.sortedKeys]
            let list = snapshot.values.sorted { $0.rel < $1.rel }
            if let data = try? enc.encode(list) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Waits for pending catalog writes (on quit, and before anything reads catalog.json from disk).
    static func flush() { writer.sync {} }

    func url(for rel: String) -> URL { root.appendingPathComponent(rel) }

    subscript(rel: String) -> PhotoRecord? {
        get { records[rel] }
        set {
            records[rel] = newValue
            if newValue == nil { removed.insert(rel); changed.remove(rel) } else { changed.insert(rel) }
            dirty = true
        }
    }

    func update(_ rel: String, _ change: (inout PhotoRecord) -> Void) {
        guard var r = records[rel] else { return }
        change(&r)
        records[rel] = r
        changed.insert(rel)
        dirty = true
    }

    /// Syncs the catalog with what's on disk: adds new originals (reading EXIF), drops vanished ones.
    func scan() {
        let fm = FileManager.default
        var seen = Set<String>()
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                    options: [.skipsHiddenFiles]) else { return }
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in e {
            if Self.derivedFolders.contains(url.lastPathComponent.lowercased()) { e.skipDescendants(); continue }
            guard Self.photoExtensions.contains(url.pathExtension.lowercased()) || Self.videoExtensions.contains(url.pathExtension.lowercased()),
                  let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true
            else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(rootPath.count + 1))
            seen.insert(rel)
            let size = Int64(v.fileSize ?? 0)
            if let existing = records[rel], existing.size == size { continue }
            var rec = PhotoRecord(rel: rel, size: size)
            if Self.isVideo(rel) {
                rec.captureDate = ImageMeta.videoDate(url)
            } else if let meta = ImageMeta.read(url) {
                rec.captureDate = meta.date
                rec.camera = meta.camera
                rec.lens = meta.lens
                rec.exposureSummary = meta.summary
            }
            if let old = records[rel] { rec.flag = old.flag; rec.edits = old.edits; rec.exports = old.exports }
            records[rel] = rec
            changed.insert(rel)
            dirty = true
        }
        for rel in records.keys where !seen.contains(rel) { records.removeValue(forKey: rel); removed.insert(rel); changed.remove(rel); dirty = true }
        // Forget edits the user deleted in Finder.
        for (rel, r) in records where !r.edits.isEmpty {
            let kept = r.edits.filter { fm.fileExists(atPath: root.appendingPathComponent($0).path) }
            if kept.count != r.edits.count { records[rel]?.edits = kept; changed.insert(rel); dirty = true }
        }
        save()
    }

    /// Records sorted by capture time (then name).
    func sorted(folder: String? = nil, filter: LibraryFilter = .all) -> [PhotoRecord] {
        records.values
            .filter { folder == nil || $0.folder == folder }
            .filter { filter.matches($0) }
            .sorted { ($0.captureDate ?? .distantPast, $0.rel) < ($1.captureDate ?? .distantPast, $1.rel) }
    }

    var folders: [(name: String, count: Int)] {
        Dictionary(grouping: records.values, by: \.folder)
            .map { ($0.key, $0.value.count) }
            .sorted { $0.0 > $1.0 }
    }
}

/// EXIF helpers.
enum ImageMeta {
    struct Info { var date: Date?; var camera: String?; var lens: String?; var summary: String? }

    private static let exifDate: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy:MM:dd HH:mm:ss"; return f
    }()

    /// Creation date from the movie's metadata, else the file's date (R5 Sync sets it to the capture time).
    static func videoDate(_ url: URL) -> Date? {
        let asset = AVURLAsset(url: url)
        if let d = asset.creationDate?.dateValue { return d }
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    static func read(_ url: URL) -> Info? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return nil }
        let exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] ?? [:]
        var info = Info()
        if let s = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String { info.date = exifDate.date(from: s) }
        info.camera = tiff[kCGImagePropertyTIFFModel as String] as? String
        info.lens = (exif[kCGImagePropertyExifLensModel as String] as? String) ?? (aux["LensModel"] as? String)
        var parts: [String] = []
        if let t = exif[kCGImagePropertyExifExposureTime as String] as? Double, t > 0 {
            parts.append(t >= 1 ? String(format: "%.1f s", t) : "1/\(Int((1 / t).rounded())) s")
        }
        if let f = exif[kCGImagePropertyExifFNumber as String] as? Double { parts.append(String(format: "f/%.1f", f)) }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first { parts.append("ISO \(iso)") }
        if let fl = exif[kCGImagePropertyExifFocalLength as String] as? Double { parts.append("\(Int(fl)) mm") }
        info.summary = parts.isEmpty ? nil : parts.joined(separator: " · ")
        return info
    }
}

import ImageIO
