import Testing
import Foundation
import CoreImage
@testable import R5Sync

@Suite struct DateRangeTests {
    @Test func relativeDurations() throws {
        let d = try #require(DateRange.parseDate("48h"))
        #expect(abs(Date().timeIntervalSince(d) - 48 * 3600) < 5)
        #expect(DateRange.parseDate("7d") != nil)
        #expect(DateRange.parseDate("90m") != nil)
        #expect(DateRange.parseDate("nonsense") == nil)
    }
    @Test func dayEndInclusive() throws {
        let start = try #require(DateRange.parseDate("2026-12-10"))
        let end = try #require(DateRange.parseDate("2026-12-10", endOfDay: true))
        #expect(end.timeIntervalSince(start) == 86399)
        let r = DateRange(since: start, until: end)
        #expect(r.contains(start.addingTimeInterval(3600)))
        #expect(!r.contains(end.addingTimeInterval(2)))
    }
    @Test func undatedOnlyWithoutFilter() {
        #expect(DateRange(since: nil, until: nil).contains(nil))
        #expect(!DateRange(since: Date(), until: nil).contains(nil))
    }
}

@Suite struct RecipeTests {
    @Test func partialRecipeDecodes() throws {
        let r = try JSONDecoder().decode(EditRecipe.self, from: Data(#"{"exposure":0.5,"skinSmoothing":20}"#.utf8))
        #expect(r.exposure == 0.5)
        #expect(r.skinSmoothing == 20)
        #expect(r.contrast == 0)
        #expect(r.crop.isFull)
    }
    @Test func clampsAIOutput() {
        var r = EditRecipe()
        r.exposure = 9; r.straighten = -40; r.vignette = -5; r.temperature = .nan; r.skinSmoothing = 400
        let c = r.clamped()
        #expect(c.exposure == 3)
        #expect(c.straighten == -15)
        #expect(c.vignette == 0)
        #expect(c.temperature == 0)
        #expect(c.skinSmoothing == 100)
    }
    @Test func pasteWithoutGeometry() {
        var r = EditRecipe()
        r.straighten = 3; r.crop = .init(x: 0.1, y: 0.1, width: 0.5, height: 0.5); r.exposure = 1
        let g = r.withoutGeometry
        #expect(g.straighten == 0 && g.crop.isFull && g.exposure == 1)
    }
    @Test func renderingIsStableForIdentity() {
        // A neutral recipe must not change the image (mean colour within rounding).
        let img = CIImage(color: CIColor(red: 0.4, green: 0.5, blue: 0.6)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        let out = Develop.applyTone(img, EditRecipe())
        let ctx = CIContext()
        var px = [Float](repeating: 0, count: 4)
        ctx.render(out.cropped(to: CGRect(x: 32, y: 32, width: 1, height: 1)), toBitmap: &px, rowBytes: 16,
                   bounds: CGRect(x: 32, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        #expect(abs(px[0] - 0.4) < 0.02 && abs(px[1] - 0.5) < 0.02 && abs(px[2] - 0.6) < 0.02)
    }
}

@Suite struct CostTests {
    @Test func cacheAndBatchPricing() {
        var u = ClaudeClient.Usage(inputTokens: 1_000_000, outputTokens: 0)
        u.model = "claude-opus-5-5"
        #expect(abs(ClaudeClient.usd(u) - 4) < 1e-9)
        u.batch = true
        #expect(abs(ClaudeClient.usd(u) - 2) < 1e-9)
        var c = ClaudeClient.Usage(inputTokens: 0, outputTokens: 0)
        c.model = "claude-opus-5-5"; c.cacheRead = 1_000_000
        #expect(abs(ClaudeClient.usd(c) - 0.2) < 1e-9)
        var h = ClaudeClient.Usage(inputTokens: 0, outputTokens: 1_000_000)
        h.model = "claude-haiku-5-5"
        #expect(abs(ClaudeClient.usd(h) - 0.5) < 1e-9)
    }
}

@Suite struct BackupTests {
    @Test func sha256KnownValue() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("r5test-\(UUID()).txt")
        try Data("abc".utf8).write(to: u)
        defer { try? FileManager.default.removeItem(at: u) }
        let h = try ChecksumStore.sha256(u)
        #expect(h == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
    @Test func checksumStorePersists() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("r5lib-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = ChecksumStore(root: root); s.set("2026-12-12/A.CR3", "deadbeef"); s.save()
        #expect(ChecksumStore(root: root)["2026-12-12/A.CR3"] == "deadbeef")
    }
    @Test func streamedCopyMatchesAndHashes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r5copy-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for size in [0, 1, 8 << 20, (8 << 20) + 12345, 21 << 20] {
            let src = dir.appendingPathComponent("s\(size)"), dst = dir.appendingPathComponent("d\(size)")
            var bytes = [UInt8](repeating: 0, count: size)
            for i in 0..<size { bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ i >> 9) }
            try Data(bytes).write(to: src)
            let h = try ChecksumStore.copyAndHash(from: src, to: dst)
            let copied = try Data(contentsOf: dst), expected = try ChecksumStore.sha256(src)
            #expect(copied == Data(bytes))
            #expect(h == expected)
        }
    }
    @Test func cloudFolderModeSkipsRAW() {
        let b = ExtraBackup(path: "/tmp/x", mode: .jpegs)
        #expect(b.includes("2026-12-12/Edits/4P0A1-ai1.jpg"))
        #expect(!b.includes("2026-12-12/4P0A1.CR3"))
        #expect(ExtraBackup(path: "/tmp/x").includes("2026-12-12/4P0A1.CR3"))
    }
    @Test func safeToFormatNeedsEveryFileCopied() {
        var s = SafeStatus(nasChecked: true)
        s.total = 10; s.onMac = 2; s.onNAS = 10; s.onBoth = 2; s.empty = 1
        #expect(s.safe && s.headline.contains("8 on the NAS only") && s.headline.contains("1 empty"))
        s.onNAS = 10; s.onMac = 10; s.onBoth = 10
        #expect(s.safe && s.headline.contains("Mac and the NAS"))
        s.missingCount = 1
        #expect(!s.safe && s.headline.hasPrefix("Not safe"))
    }
}

@Suite struct ExtrasTests {
    @Test func versionCompare() {
        #expect(Updater.isNewer("1.2.0", than: "1.1.9"))
        #expect(Updater.isNewer("1.10", than: "1.9"))
        #expect(!Updater.isNewer("1.1", than: "1.1.0"))
        #expect(!Updater.isNewer("1.0.9", than: "1.1"))
    }
    @Test func deepCheckNeedsEveryFileMatched() {
        var d = DeepCheck(); d.total = 3; d.matched = 3; d.finished = true
        #expect(d.clean)
        d.missing = ["A.CR3"]
        #expect(!d.clean && d.headline.contains("1 missing"))
        var c = DeepCheck(); c.total = 3; c.matched = 3
        #expect(!c.clean)            // not finished yet
    }
    @Test func galleryEscapesCaptions() {
        let html = LibraryEngine.galleryHTML(title: "A <b>&", items: [("4P0A1", "say \"hi\" <script>")])
        #expect(html.contains("A &lt;b&gt;&amp;"))
        #expect(!html.contains("<script>alert"))
        #expect(html.contains("say &quot;hi&quot; &lt;script&gt;"))
        #expect(html.contains("photos/4P0A1.jpg"))
    }
}

@Suite struct SpeedTests {
    @Test func backgroundSaveReachesDiskAndGenerationBumps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("r5speed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("2026-12-12"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = Catalog(root: root)
        let g0 = c.generation
        c["2026-12-12/A.CR3"] = PhotoRecord(rel: "2026-12-12/A.CR3", size: 10)
        #expect(c.generation > g0)
        c.update("2026-12-12/A.CR3") { $0.flag = .pick }
        c.save()
        let reread = Catalog(root: root)          // load() waits for pending writes
        #expect(reread["2026-12-12/A.CR3"]?.flag == .pick)
    }
}

/// Runs against real camera files when R5_TEST_CR3_DIR points at a folder of CR3s (skipped otherwise).
@Suite struct CR3PreviewTests {
    @Test func fastPreviewMatchesOrientationAndIsQuick() throws {
        guard let dir = ProcessInfo.processInfo.environment["R5_TEST_CR3_DIR"] else { return }
        let src = URL(fileURLWithPath: dir)
        let files = try FileManager.default.contentsOfDirectory(at: src, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.uppercased() == "CR3" }.sorted { $0.path < $1.path }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("r5cr3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = (ProcessInfo.processInfo.environment["R5_TEST_CR3_NAMES"] ?? "").split(separator: ",").map(String.init)
        let pick = names.isEmpty ? Array(files.prefix(24)) : files.filter { names.contains($0.lastPathComponent) }
        for f in pick { try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(f.lastPathComponent), withDestinationURL: f) }
        let t = Date()
        for f in pick { try ThumbnailCache.build(root: root, rel: f.lastPathComponent) }
        let ms = Date().timeIntervalSince(t) * 1000 / Double(pick.count)
        print("fast preview: \(Int(ms)) ms/photo over \(pick.count)")
        for f in pick {
            let p = ThumbnailCache.previewURL(root: root, rel: f.lastPathComponent)
            let s = try #require(CGImageSourceCreateWithURL(p as CFURL, nil))
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any])
            let w = props[kCGImagePropertyPixelWidth] as! Int, h = props[kCGImagePropertyPixelHeight] as! Int
            let raw = try #require(CGImageSourceCreateWithURL(f as CFURL, nil))
            let rp = try #require(CGImageSourceCopyPropertiesAtIndex(raw, 0, nil) as? [CFString: Any])
            let o = rp[kCGImagePropertyOrientation] as? Int ?? 1
            let rw = rp[kCGImagePropertyPixelWidth] as! Int, rh = rp[kCGImagePropertyPixelHeight] as! Int
            let portrait = (o >= 5) ? rw > rh : rh > rw
            print("\(f.lastPathComponent) o=\(o) preview \(w)x\(h)")
            #expect((h > w) == portrait)
            if let out = ProcessInfo.processInfo.environment["R5_TEST_OUT"] {
                try? FileManager.default.copyItem(at: p, to: URL(fileURLWithPath: out).appendingPathComponent(f.lastPathComponent + ".jpg"))
            }
        }
    }
}

@Suite struct CatalogStoreTests {
    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("r5db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func migratesJSONOnceAndKeepsBackup() throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let meta = Catalog.metaDir(for: root)
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        var a = PhotoRecord(rel: "2026-12-12/A.CR3", size: 1); a.flag = .pick
        let b = PhotoRecord(rel: "2026-12-13/B.CR3", size: 2)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode([a, b]).write(to: meta.appendingPathComponent("catalog.json"))
        let c = Catalog(root: root)
        #expect(c.records.count == 2)
        #expect(FileManager.default.fileExists(atPath: meta.appendingPathComponent("catalog.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: meta.appendingPathComponent("catalog.json").path))
        #expect(FileManager.default.fileExists(atPath: meta.appendingPathComponent("catalog-v1.json").path))
        #expect(Catalog(root: root)["2026-12-12/A.CR3"]?.flag == .pick)
    }

    @Test func writesOnlyChangesAndDeletes() throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let c = Catalog(root: root)
        for i in 0..<500 { c["2026-12-12/\(i).CR3"] = PhotoRecord(rel: "2026-12-12/\(i).CR3", size: Int64(i)) }
        c.save()
        c.update("2026-12-12/7.CR3") { $0.rating = 4 }
        c["2026-12-12/8.CR3"] = nil
        c.save()
        let again = Catalog(root: root)
        #expect(again.records.count == 499)
        #expect(again["2026-12-12/7.CR3"]?.rating == 4)
        #expect(again["2026-12-12/8.CR3"] == nil)
    }
}

@Suite struct EnhanceTests {
    @Test func similarityRecoversAKnownTransform() throws {
        let t = CGAffineTransform(rotationAngle: 0.3).scaledBy(x: 1.7, y: 1.7).concatenating(CGAffineTransform(translationX: 40, y: -12))
        let src = [CGPoint(x: 10, y: 20), CGPoint(x: 80, y: 22), CGPoint(x: 45, y: 60), CGPoint(x: 20, y: 90), CGPoint(x: 75, y: 92)]
        let dst = src.map { $0.applying(t) }
        let m = try #require(FaceRestorer.similarity(from: src, to: dst))
        for (p, q) in zip(src, dst) {
            let r = p.applying(m)
            #expect(abs(r.x - q.x) < 1e-6 && abs(r.y - q.y) < 1e-6)
        }
    }

    @Test func modelCatalogIsComplete() {
        for n in RestoreModels.restoreNames + ["R5Faces"] { #expect(RestoreModels.catalog[n] != nil) }
        var o = EnhanceOptions(); o.faces = true; o.strength = .strong
        #expect(LibraryEngine.enhanceModelNames(o, strength: nil) == ["R5Restore-Strong", "R5Faces"])
    }
}
