import CoreGraphics
import CoreImage
import CryptoKit
import CoreML
import CoreVideo
import Foundation
import ImageIO
import Metal
import Accelerate
import Vision

// MARK: - Options

/// "Enhance": a final restoration pass. Claude plans it (how much denoise, faces or not, tone fixes, or skip a
/// photo no tool can save), a restoration model does the pixels (on this Mac or in the cloud), and Claude checks
/// the result against the original before it is kept. The output is a new copy in Edits/.
struct EnhanceOptions: Sendable {
    enum Provider: String, CaseIterable, Identifiable, Sendable { case mac, cloud; var id: Self { self } }
    enum Strength: String, CaseIterable, Identifiable, Sendable { case auto, light, medium, strong; var id: Self { self } }
    enum Quality: String, CaseIterable, Identifiable, Sendable { case best, fast; var id: Self { self } }

    var provider: Provider = .mac
    var strength: Strength = .auto
    var quality: Quality = .best          // on-device: best = full resolution, fast = half (≈4× quicker)
    var faces = false                     // face repair (GFPGAN); Claude can still skip it per photo
    var plan = true                       // Claude decides strength/faces/tone and skips unrecoverable shots
    var check = true                      // Claude compares before/after and softens or rejects bad results
    var look = true                       // apply Claude's tone and color fixes from the plan
    var upscale = 1                       // 1 or 2 (2× only when the result stays under 100 MP)
    var fromRAW = false                   // develop the RAW (more highlight room) instead of the camera's own full-size JPEG
    var format: OutputFormat = .jpeg
}

// MARK: - Models

/// The Core ML restoration models, downloaded from the project's GitHub release on first use and compiled
/// for this Mac. Kept in ~/Library/Application Support/R5Sync/Models.
final class RestoreModels: @unchecked Sendable {
    static let shared = RestoreModels()
    static let releaseBase = "https://github.com/redbotster/r5-sync/releases/download/models-v1/"
    /// name → (sha256 of the zip, download size in bytes)
    static let catalog: [String: (sha: String, bytes: Int)] = [
        "R5Restore-Strong": ("60a589f0f9420365e6a943f4dc4ad8426ec2a1e6355e7dd7c1e8b4d89ee9010b", 2_286_154),
        "R5Restore-Medium": ("3baae1ca33c3ad525d994b1059d99e9b83668b66395f3c9445075d61f64ffb5d", 2_286_236),
        "R5Restore-Light": ("721bef0baca8bae15a8bb5abbd86a6ec6524095edf21fa81d2d1611e75914f7d", 2_286_122),
        "R5Faces": ("183ddc22c4752a747a8d0bf230f7559398f125954fc10845476d9d8ca79e0a04", 72_968_302),
    ]
    static let restoreNames = ["R5Restore-Light", "R5Restore-Medium", "R5Restore-Strong"]

    let dir: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("R5Sync/Models", isDirectory: true)
    private var loaded: [String: MLModel] = [:]
    private let lock = NSLock()

    func compiledURL(_ name: String) -> URL { dir.appendingPathComponent(name + ".mlmodelc", isDirectory: true) }
    func isInstalled(_ name: String) -> Bool { FileManager.default.fileExists(atPath: compiledURL(name).path) }
    var installed: [String] { Self.catalog.keys.filter(isInstalled).sorted() }
    var bytesOnDisk: Int64 {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var n: Int64 = 0
        for case let u as URL in e { n += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return n
    }
    func downloadBytes(_ names: [String]) -> Int { names.filter { !isInstalled($0) }.reduce(0) { $0 + (Self.catalog[$1]?.bytes ?? 0) } }

    /// Downloads, verifies and compiles any missing models.
    func ensure(_ names: [String], progress: @escaping @Sendable (String) async -> Void) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in names where !isInstalled(name) {
            guard let entry = Self.catalog[name], let url = URL(string: Self.releaseBase + name + ".zip") else {
                throw SyncError("Unknown model \(name)")
            }
            await progress("Downloading \(name) (\(ByteCountFormatter.string(fromByteCount: Int64(entry.bytes), countStyle: .file)))…")
            let (tmp, resp) = try await URLSession.shared.download(from: url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw SyncError("Couldn't download \(name)") }
            guard try SHA256File.hex(tmp) == entry.sha else { throw SyncError("\(name) failed its checksum; not installed") }
            let work = dir.appendingPathComponent(".unpack-\(name)", isDirectory: true)
            try? FileManager.default.removeItem(at: work)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", tmp.path, work.path]
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw SyncError("Couldn't unpack \(name)") }
            await progress("Preparing \(name) for this Mac…")
            let compiled = try await MLModel.compileModel(at: work.appendingPathComponent(name + ".mlpackage"))
            try? FileManager.default.removeItem(at: compiledURL(name))
            try FileManager.default.moveItem(at: compiled, to: compiledURL(name))
            try? FileManager.default.moveItem(at: work.appendingPathComponent("LICENSE.txt"),
                                              to: dir.appendingPathComponent(name + "-LICENSE.txt"))
            try? FileManager.default.removeItem(at: work)
        }
    }

    func remove() {
        lock.lock(); loaded.removeAll(); lock.unlock()
        try? FileManager.default.removeItem(at: dir)
    }

    func model(_ name: String) throws -> MLModel {
        lock.lock(); defer { lock.unlock() }
        if let m = loaded[name] { return m }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        // On Macs with two GPUs, use the discrete one (the default can be the slower integrated GPU).
        if let fast = MTLCopyAllDevices().first(where: { !$0.isLowPower && !$0.isRemovable }) { cfg.preferredMetalDevice = fast }
        let m = try MLModel(contentsOf: compiledURL(name), configuration: cfg)
        loaded[name] = m
        return m
    }
}

enum SHA256File {
    static func hex(_ url: URL) throws -> String {
        var h = SHA256()
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        while let d = try fh.read(upToCount: 4 << 20), !d.isEmpty { h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Bitmaps

/// A CGContext over memory we own, in the image's color space (BGRA, premultiplied).
private struct Bitmap {
    let ctx: CGContext
    init?(width: Int, height: Int, space: CGColorSpace) {
        guard let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        c.interpolationQuality = .high
        ctx = c
    }
}

private enum PixelBuffers {
    static func make(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        return pb
    }

    /// Draws `img` (already the right size) into a new BGRA buffer.
    static func from(_ img: CGImage, width: Int, height: Int, space: CGColorSpace, draw: (CGContext) -> Void) -> CVPixelBuffer? {
        guard let pb = make(width, height) else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        draw(ctx)
        return pb
    }

    static func image(_ pb: CVPixelBuffer, space: CGColorSpace) -> CGImage? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb),
              let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        return ctx.makeImage()   // copies, so the buffer can be reused
    }
}

// MARK: - Restore (tiled)

enum Restorer {
    static let tile = 256, overlap = 16, modelScale = 4

    /// Restores a whole image tile by tile. `inputScale` < 1 works on a smaller copy (faster, softer);
    /// the result has `outputScale` × the original size.
    static func restore(_ img: CGImage, model: MLModel, inputScale: Double, outputScale: Double,
                        progress: (Double) -> Void, cancelled: () -> Bool) throws -> CGImage {
        let space = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        // Working copy at the input scale.
        // Working copy at the input scale, in a bitmap we can read directly (BGRA, same layout as the model's buffers).
        let W = max(tile, Int((Double(img.width) * inputScale).rounded())), H = max(tile, Int((Double(img.height) * inputScale).rounded()))
        guard let srcBM = Bitmap(width: W, height: H, space: space), let srcBase = srcBM.ctx.data else { throw SyncError("Out of memory") }
        srcBM.ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        let srcBPR = srcBM.ctx.bytesPerRow
        let outW = Int((Double(img.width) * outputScale).rounded()), outH = Int((Double(img.height) * outputScale).rounded())
        let f = Double(outW) / Double(W)          // source px → output px
        guard let canvas = Bitmap(width: outW, height: outH, space: space), let outBase = canvas.ctx.data else { throw SyncError("Out of memory") }
        let outBPR = canvas.ctx.bytesPerRow

        func spans(_ total: Int) -> [(origin: Int, start: Int, end: Int)] {
            var origins = Array(stride(from: 0, to: max(1, total - tile), by: tile - 2 * overlap))
            if origins.last != total - tile { origins.append(total - tile) }
            var out: [(Int, Int, Int)] = []
            var cursor = 0
            for (i, o) in origins.enumerated() {
                let end = i == origins.count - 1 ? total : o + tile - overlap
                if end > cursor { out.append((o, cursor, end)); cursor = end }
            }
            return out
        }
        let xs = spans(W), ys = spans(H)
        let total = Double(xs.count * ys.count)
        var done = 0.0
        let lock = NSLock()
        var failure: Error?
        // Two workers keep the GPU busy while the other copies and scales (rows split between them).
        let workers = 2
        DispatchQueue.concurrentPerform(iterations: workers) { w in
          guard let input = PixelBuffers.make(tile, tile) else { lock.lock(); failure = SyncError("Out of memory"); lock.unlock(); return }
          // Bitmap memory is top-down (row 0 = top), like CGImage cropping coordinates.
          for (yi, y) in ys.enumerated() where yi % workers == w {
            for x in xs {
                lock.lock(); let stop = failure != nil || cancelled(); lock.unlock()
                if stop { return }
                do { try autoreleasepool {
                    CVPixelBufferLockBaseAddress(input, [])
                    let ib = CVPixelBufferGetBaseAddress(input)!, ibpr = CVPixelBufferGetBytesPerRow(input)
                    for row in 0..<tile {
                        memcpy(ib + row * ibpr, srcBase + (y.origin + row) * srcBPR + x.origin * 4, tile * 4)
                    }
                    CVPixelBufferUnlockBaseAddress(input, [])
                    let fp = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)])
                    let out = try model.prediction(from: fp)
                    guard let pb = out.featureValue(for: "restored")?.imageBufferValue else { throw SyncError("The model returned nothing") }
                    // Keep the inner part of the tile and scale it straight into the canvas (Lanczos).
                    let s = modelScale
                    let kx = (x.start - x.origin) * s, ky = (y.start - y.origin) * s
                    let kw = (x.end - x.start) * s, kh = (y.end - y.start) * s
                    let dx = Int((Double(x.start) * f).rounded()), dy = Int((Double(y.start) * f).rounded())
                    let dw = min(outW, Int((Double(x.end) * f).rounded())) - dx, dh = min(outH, Int((Double(y.end) * f).rounded())) - dy
                    guard dw > 0, dh > 0 else { return }
                    CVPixelBufferLockBaseAddress(pb, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                    let pbpr = CVPixelBufferGetBytesPerRow(pb)
                    var srcV = vImage_Buffer(data: CVPixelBufferGetBaseAddress(pb)! + ky * pbpr + kx * 4,
                                             height: vImagePixelCount(kh), width: vImagePixelCount(kw), rowBytes: pbpr)
                    var dstV = vImage_Buffer(data: outBase + dy * outBPR + dx * 4,
                                             height: vImagePixelCount(dh), width: vImagePixelCount(dw), rowBytes: outBPR)
                    if kw == dw && kh == dh {
                        vImageCopyBuffer(&srcV, &dstV, 4, vImage_Flags(kvImageNoFlags))
                    } else {
                        vImageScale_ARGB8888(&srcV, &dstV, nil, vImage_Flags(kvImageHighQualityResampling))
                    }
                } } catch { lock.lock(); failure = failure ?? error; lock.unlock(); return }
                lock.lock(); done += 1; progress(done / total); lock.unlock()
            }
          }
        }
        if let failure { throw failure }
        if cancelled() { throw CancellationError() }
        guard let result = canvas.ctx.makeImage() else { throw SyncError("Out of memory") }
        return result
    }
}

// MARK: - Faces

enum FaceRestorer {
    /// GFPGAN's 5-point template for a 512×512 aligned face (eyes, nose tip, mouth corners; top-left origin).
    static let template: [CGPoint] = [CGPoint(x: 192.98138, y: 239.94708), CGPoint(x: 318.90277, y: 240.1936),
                                      CGPoint(x: 256.63416, y: 314.01935), CGPoint(x: 201.26117, y: 371.41043),
                                      CGPoint(x: 313.08905, y: 371.15118)]

    struct Result {
        let image: CGImage; let faces: Int; let boxes: [CGRect]
        var found = 0, tooSmall = 0, tooLarge = 0, noLandmarks = 0
        var summary: String {
            var parts = ["\(faces) of \(found) face(s) repaired"]
            if tooSmall > 0 { parts.append("\(tooSmall) too small") }
            if tooLarge > 0 { parts.append("\(tooLarge) already sharp/large") }
            if noLandmarks > 0 { parts.append("\(noLandmarks) without clear features") }
            return parts.joined(separator: ", ")
        }
    }

    /// Finds faces, restores each one at 512×512 and blends it back with a soft edge.
    /// `amount` 0…1 mixes the restored face with the original (0.6–0.8 keeps it natural).
    static func restore(_ img: CGImage, model: MLModel, amount: Double, cancelled: () -> Bool) throws -> Result {
        let W = img.width, H = img.height
        let space = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        // Detect on a smaller copy (fast); landmarks are scaled back up.
        let detectScale = min(1, 3000.0 / Double(max(W, H)))
        let dw = Int(Double(W) * detectScale), dh = Int(Double(H) * detectScale)
        guard let small = Bitmap(width: dw, height: dh, space: space) else { throw SyncError("Out of memory") }
        small.ctx.draw(img, in: CGRect(x: 0, y: 0, width: dw, height: dh))
        guard let smallImg = small.ctx.makeImage() else { throw SyncError("Out of memory") }
        // Rectangles first (finds more faces than the landmarks request alone), then landmarks for those.
        let handler = VNImageRequestHandler(cgImage: smallImg, options: [:])
        let rects = VNDetectFaceRectanglesRequest()
        try handler.perform([rects])
        let found = (rects.results ?? []).filter { $0.confidence > 0.5 }
        let req = VNDetectFaceLandmarksRequest()
        req.inputFaceObservations = found
        if !found.isEmpty { try handler.perform([req]) }
        let observations = req.results ?? []

        guard let canvas = Bitmap(width: W, height: H, space: space) else { throw SyncError("Out of memory") }
        canvas.ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        let mask = softMask()
        var count = 0, tooSmall = 0, tooLarge = 0, noLM = 0
        var boxes: [CGRect] = []
        for obs in observations {
            if cancelled() { throw CancellationError() }
            guard let lm = obs.landmarks, let pts = fivePoints(lm, size: CGSize(width: dw, height: dh)) else { noLM += 1; continue }
            // Back to full-resolution, top-left coordinates.
            let src = pts.map { CGPoint(x: $0.x / detectScale, y: Double(H) - $0.y / detectScale) }
            let eyeDist = hypot(src[1].x - src[0].x, src[1].y - src[0].y)
            // Tiny faces have nothing to work with; big ones are already sharp (and would lose detail at 512 px).
            if eyeDist <= 14 { tooSmall += 1; continue }
            // Faces up to ~2.2× the model's size still gain (noise, softness); past that they'd lose real detail.
            let relSize = eyeDist / 126
            if relSize >= 2.2 { tooLarge += 1; continue }
            let faceAmount = relSize > 1.3 ? amount * 0.7 : amount
            guard let m = similarity(from: src, to: template) else { continue }
            // Aligned 512×512 crop: image (top-left) → face (top-left).
            guard let input = PixelBuffers.from(img, width: 512, height: 512, space: space, draw: { ctx in
                ctx.translateBy(x: 0, y: 512); ctx.scaleBy(x: 1, y: -1)          // top-left coordinates
                ctx.concatenate(m)                                                 // image → face
                ctx.translateBy(x: 0, y: CGFloat(H)); ctx.scaleBy(x: 1, y: -1)     // draw the image upright
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
            }) else { continue }
            let out = try model.prediction(from: try MLDictionaryFeatureProvider(dictionary: ["face": MLFeatureValue(pixelBuffer: input)]))
            guard let pb = out.featureValue(for: "restored")?.imageBufferValue,
                  let face = PixelBuffers.image(pb, space: space) else { continue }
            // Paste back: face (top-left) → image (top-left) = m⁻¹, inside the soft mask.
            let c = canvas.ctx
            c.saveGState()
            c.translateBy(x: 0, y: CGFloat(H)); c.scaleBy(x: 1, y: -1)             // image top-left coordinates
            c.concatenate(m.inverted())                                            // face → image
            c.translateBy(x: 0, y: 512); c.scaleBy(x: 1, y: -1)                    // draw the face upright
            c.clip(to: CGRect(x: 0, y: 0, width: 512, height: 512), mask: mask)
            c.setAlpha(CGFloat(max(0, min(1, faceAmount))))
            c.draw(face, in: CGRect(x: 0, y: 0, width: 512, height: 512))
            c.restoreGState()
            count += 1
            let b = obs.boundingBox
            boxes.append(CGRect(x: b.minX * Double(W), y: (1 - b.maxY) * Double(H), width: b.width * Double(W), height: b.height * Double(H)))
        }
        guard let result = canvas.ctx.makeImage() else { throw SyncError("Out of memory") }
        return Result(image: result, faces: count, boxes: boxes, found: max(found.count, observations.count),
                      tooSmall: tooSmall, tooLarge: tooLarge, noLandmarks: noLM)
    }

    /// Eyes (by x), nose, mouth corners in Vision image coordinates (bottom-left origin).
    static func fivePoints(_ lm: VNFaceLandmarks2D, size: CGSize) -> [CGPoint]? {
        func pts(_ r: VNFaceLandmarkRegion2D?) -> [CGPoint] { r?.pointsInImage(imageSize: size) ?? [] }
        func center(_ p: [CGPoint]) -> CGPoint? {
            p.isEmpty ? nil : CGPoint(x: p.map(\.x).reduce(0, +) / Double(p.count), y: p.map(\.y).reduce(0, +) / Double(p.count))
        }
        guard let a = center(pts(lm.leftPupil)) ?? center(pts(lm.leftEye)),
              let b = center(pts(lm.rightPupil)) ?? center(pts(lm.rightEye)),
              let nose = center(pts(lm.nose)) else { return nil }
        let lips = pts(lm.outerLips)
        guard let ml = lips.min(by: { $0.x < $1.x }), let mr = lips.max(by: { $0.x < $1.x }) else { return nil }
        let (e1, e2) = a.x < b.x ? (a, b) : (b, a)
        return [e1, e2, nose, ml, mr]
    }

    /// Least-squares similarity transform (rotation, uniform scale, translation) mapping src → dst.
    static func similarity(from src: [CGPoint], to dst: [CGPoint]) -> CGAffineTransform? {
        let n = Double(src.count)
        let sx = src.map(\.x).reduce(0, +) / n, sy = src.map(\.y).reduce(0, +) / n
        let tx = dst.map(\.x).reduce(0, +) / n, ty = dst.map(\.y).reduce(0, +) / n
        var a = 0.0, b = 0.0, d = 0.0
        for (p, q) in zip(src, dst) {
            let px = p.x - sx, py = p.y - sy, qx = q.x - tx, qy = q.y - ty
            a += px * qx + py * qy
            b += px * qy - py * qx
            d += px * px + py * py
        }
        guard d > 0 else { return nil }
        let ca = a / d, cb = b / d     // scale·cos, scale·sin
        // x' = ca·x − cb·y + e ;  y' = cb·x + ca·y + f
        let e = tx - (ca * sx - cb * sy), f = ty - (cb * sx + ca * sy)
        return CGAffineTransform(a: ca, b: cb, c: -cb, d: ca, tx: e, ty: f)
    }

    /// White face area fading to black at the edges of the 512 crop.
    static func softMask() -> CGImage {
        let size = 512
        let gray = CGColorSpaceCreateDeviceGray()
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: gray,
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let ci = CIImage(color: .white).cropped(to: CGRect(x: 64, y: 48, width: 384, height: 430))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 28])
            .cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
        let rendered = CIContext().createCGImage(ci, from: CGRect(x: 0, y: 0, width: size, height: size), format: .L8, colorSpace: gray)
        if let r = rendered { ctx.draw(r, in: CGRect(x: 0, y: 0, width: size, height: size)) }
        return ctx.makeImage()!
    }
}

// MARK: - Cloud (Replicate)

/// Cloud restoration through Replicate. Default model: nightmareai/real-esrgan (with optional GFPGAN faces).
/// The photo is sent at 2048 px and restored 4× back to full size.
enum CloudRestore {
    static let keychainService = "local.r5sync.replicate"
    static var model: String { SyncEngine.defaults.string(forKey: "cloudRestoreModel") ?? "nightmareai/real-esrgan" }
    static var isConfigured: Bool {
        if let t = ProcessInfo.processInfo.environment["REPLICATE_API_TOKEN"], !t.isEmpty { return true }
        return SyncEngine.defaults.bool(forKey: "replicateTokenStored")
    }
    static let estimateUSD = 0.01

    static func token() -> String? {
        if let t = ProcessInfo.processInfo.environment["REPLICATE_API_TOKEN"], !t.isEmpty { return t }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let d = item as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    static func setToken(_ token: String?) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService]
        SecItemDelete(base as CFDictionary)
        guard let token, !token.isEmpty else { SyncEngine.defaults.set(false, forKey: "replicateTokenStored"); return true }
        var add = base; add[kSecValueData as String] = Data(token.utf8); add[kSecAttrAccount as String] = "api-token"
        let ok = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        SyncEngine.defaults.set(ok, forKey: "replicateTokenStored")
        return ok
    }

    static func restore(_ img: CGImage, faces: Bool, token: String, status: @escaping @Sendable (String) async -> Void,
                        cancelled: @escaping @Sendable () -> Bool) async throws -> CGImage {
        // 1. Send a 2048 px JPEG (Real-ESRGAN works best on small inputs; 4× brings it back to 8192).
        let longEdge = 2048
        let s = min(1, Double(longEdge) / Double(max(img.width, img.height)))
        let small = ThumbnailCache.resize(img, maxPixel: Int(Double(max(img.width, img.height)) * s))
        guard let jpeg = Self.jpeg(small) else { throw SyncError("Couldn't encode the photo") }
        await status("Uploading to Replicate…")
        let fileURL = try await upload(jpeg, token: token)
        // 2. Latest version of the model, then the prediction.
        let version = try await latestVersion(token: token)
        var input: [String: Any] = ["image": fileURL, "scale": 4]
        if model.contains("real-esrgan") { input["face_enhance"] = faces }
        var pred = try await call("POST", "https://api.replicate.com/v1/predictions", token: token,
                                  body: ["version": version, "input": input], wait: true)
        await status("Restoring in the cloud…")
        let started = Date()
        while let st = pred["status"] as? String, st == "starting" || st == "processing" {
            if cancelled() {
                if let cancel = (pred["urls"] as? [String: Any])?["cancel"] as? String { _ = try? await call("POST", cancel, token: token) }
                throw CancellationError()
            }
            if Date().timeIntervalSince(started) > 600 { throw SyncError("Cloud restore timed out") }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            guard let get = (pred["urls"] as? [String: Any])?["get"] as? String else { break }
            pred = try await call("GET", get, token: token)
        }
        guard pred["status"] as? String == "succeeded" else {
            throw SyncError("Cloud restore failed: \(pred["error"] as? String ?? pred["status"] as? String ?? "unknown")")
        }
        let outString = (pred["output"] as? String) ?? (pred["output"] as? [String])?.last
        guard let outString, let outURL = URL(string: outString) else { throw SyncError("Cloud restore returned no image") }
        await status("Downloading the result…")
        let (data, _) = try await URLSession.shared.data(from: outURL)
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let restored = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw SyncError("Couldn't read the cloud result") }
        // Back to the original size and color space.
        let space = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let b = Bitmap(width: img.width, height: img.height, space: space) else { throw SyncError("Out of memory") }
        b.ctx.draw(restored, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        guard let out = b.ctx.makeImage() else { throw SyncError("Out of memory") }
        return out
    }

    private static func jpeg(_ img: CGImage) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }

    private static func latestVersion(token: String) async throws -> String {
        let m = try await call("GET", "https://api.replicate.com/v1/models/\(model)", token: token)
        guard let v = (m["latest_version"] as? [String: Any])?["id"] as? String else { throw SyncError("Replicate model \(model) not found") }
        return v
    }

    private static func upload(_ data: Data, token: String) async throws -> String {
        let boundary = "r5sync-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"content\"; filename=\"photo.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var req = URLRequest(url: URL(string: "https://api.replicate.com/v1/files")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (d, resp) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        guard let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code),
              let url = (obj["urls"] as? [String: Any])?["get"] as? String else {
            throw SyncError("Replicate upload failed: \(obj["detail"] as? String ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")")
        }
        return url
    }

    @discardableResult
    private static func call(_ method: String, _ url: String, token: String, body: [String: Any]? = nil, wait: Bool = false) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        req.timeoutInterval = 120
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if wait { req.setValue("wait=60", forHTTPHeaderField: "Prefer") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (d, resp) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw SyncError("Replicate rejected the API token") }
        if code == 402 { throw SyncError("Replicate: billing required on your account") }
        guard (200..<300).contains(code) else { throw SyncError("Replicate error (HTTP \(code)): \(obj["detail"] as? String ?? "")") }
        return obj
    }
}

// MARK: - Claude plan and check

enum EnhanceAI {
    nonisolated static let planSystem = """
    You are a senior photo retoucher doing the final restoration pass on a photographer's chosen shots. \
    You see a camera JPEG preview of the RAW and a 100% crop of the most important area. A restoration model will \
    denoise and gently sharpen; an optional face model can repair small, soft faces. Decide:
    - verdict "skip" only if no restoration can help (strong motion blur, badly missed focus): denoisers can't \
    invent real detail and you must not pretend they can.
    - denoise: light (clean ISO ≤ 1600, keep texture), medium (typical indoor/stage), strong (very high ISO, \
    heavy chroma noise).
    - faces: true only when there are small or soft faces that would benefit; never for large, already sharp faces. \
    face_amount 0.5–0.8 (lower = more natural).
    - adjust: tone and color fixes for the final look (exposure EV, temperature K shift, tint, contrast, highlights, \
    shadows, whites, blacks, vibrance, saturation, clarity), all 0 when the photo already looks right. Be subtle; \
    stage and rink lighting is colored on purpose.
    Explain in one short sentence.
    """

    nonisolated static let checkSystem = """
    You are checking an automatic photo restoration before it is saved. You see the BEFORE and AFTER of the whole \
    photo and of a 100% crop. Look for: waxy or plastic skin, smeared texture, invented detail, warped or changed \
    faces, halos, color shifts, posterization. Answer "keep" if the after is clearly as good or better, "soften" if \
    it helps but looks a little overdone (it will be blended 50/50 with the original), "reject" if it is worse or \
    changes a person's face. One short sentence why.
    """

    nonisolated static let adjustKeys = ["exposure", "temperature", "tint", "contrast", "highlights", "shadows", "whites", "blacks",
                                         "vibrance", "saturation", "clarity"]

    nonisolated static var planSchema: [String: Any] {
        let num: [String: Any] = ["type": "number"]
        let adjust: [String: Any] = ["type": "object", "additionalProperties": false, "required": adjustKeys,
                                     "properties": Dictionary(uniqueKeysWithValues: adjustKeys.map { ($0, num) })]
        return ["type": "object", "additionalProperties": false,
                "required": ["verdict", "reason", "denoise", "faces", "face_amount", "adjust"],
                "properties": ["verdict": ["type": "string", "enum": ["enhance", "skip"]],
                               "reason": ["type": "string"],
                               "denoise": ["type": "string", "enum": ["light", "medium", "strong"]],
                               "faces": ["type": "boolean"], "face_amount": num, "adjust": adjust]]
    }

    nonisolated static var checkSchema: [String: Any] {
        ["type": "object", "additionalProperties": false, "required": ["verdict", "reason"],
         "properties": ["verdict": ["type": "string", "enum": ["keep", "soften", "reject"]], "reason": ["type": "string"]]]
    }

    static func jpeg(_ img: CGImage, maxPixel: Int, quality: Double = 0.85) -> Data? {
        let small = ThumbnailCache.resize(img, maxPixel: maxPixel)
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, small, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }

    /// A 100% crop (top-left rect, clamped) as JPEG.
    static func crop(_ img: CGImage, around r: CGRect, size: Int = 900) -> Data? {
        let w = min(size, img.width), h = min(size, img.height)
        let x = max(0, min(img.width - w, Int(r.midX) - w / 2)), y = max(0, min(img.height - h, Int(r.midY) - h / 2))
        guard let c = img.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else { return nil }
        return jpeg(c, maxPixel: size, quality: 0.9)
    }

    /// The area worth inspecting: the largest face, else the most salient region, else the center.
    static func focusRect(_ img: CGImage) -> CGRect {
        let W = Double(img.width), H = Double(img.height)
        let small = ThumbnailCache.resize(img, maxPixel: 1500)
        let faces = VNDetectFaceRectanglesRequest()
        let sal = VNGenerateAttentionBasedSaliencyImageRequest()
        try? VNImageRequestHandler(cgImage: small, options: [:]).perform([faces, sal])
        func toImage(_ b: CGRect) -> CGRect { CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H) }
        if let f = (faces.results ?? []).max(by: { $0.boundingBox.width < $1.boundingBox.width }) { return toImage(f.boundingBox) }
        if let s = (sal.results?.first?.salientObjects ?? []).max(by: { $0.confidence < $1.confidence }) { return toImage(s.boundingBox) }
        return CGRect(x: W / 2 - 1, y: H / 2 - 1, width: 2, height: 2)
    }
}

// MARK: - Engine

extension LibraryEngine {
    nonisolated static func enhanceModelNames(_ o: EnhanceOptions, strength: EnhanceOptions.Strength?) -> [String] {
        var names: [String]
        switch strength ?? o.strength {
        case .light: names = ["R5Restore-Light"]
        case .medium: names = ["R5Restore-Medium"]
        case .strong: names = ["R5Restore-Strong"]
        case .auto: names = RestoreModels.restoreNames
        }
        if o.faces { names.append("R5Faces") }
        return names
    }

    /// Rough cost (Claude plan + check, plus cloud) and time per photo for the sheet and API.
    func enhanceEstimate(count: Int, options o: EnhanceOptions) -> (usd: Double, secondsEach: Double, downloadBytes: Int) {
        var usd = 0.0
        if o.plan { usd += ClaudeClient.estimateUSD(images: count * 2, pixelsLongEdge: 1200, outputTokensEach: 300) }
        if o.check { usd += ClaudeClient.estimateUSD(images: count * 4, pixelsLongEdge: 1000, outputTokensEach: 150) }
        let tileMS = SyncEngine.defaults.double(forKey: "restoreTileMS") > 0 ? SyncEngine.defaults.double(forKey: "restoreTileMS") : 125
        var secs: Double
        if o.provider == .cloud {
            usd += Double(count) * CloudRestore.estimateUSD
            secs = 30
        } else {
            let tiles = (8192.0 * 5464.0) / Double(224 * 224) * (o.quality == .fast ? 0.25 : 1)
            secs = tiles * tileMS / 1000 + 15
        }
        if o.faces { secs += 3 }
        let dl = o.provider == .mac ? RestoreModels.shared.downloadBytes(Self.enhanceModelNames(o, strength: nil)) : 0
        return (usd, secs, dl)
    }

    func enhance(rels allRels: [String], options o: EnhanceOptions) async {
        let rels = allRels.filter { !Catalog.isVideo($0) }
        guard !rels.isEmpty else { say("Enhance works on photos"); return }
        var client: ClaudeClient?
        if o.plan || o.check {
            if let auth = await ClaudeClient.auth() { client = ClaudeClient(auth: auth, feature: "enhance") }
            else { say("No Claude key: enhancing without Claude's plan and check") }
        }
        var token: String?
        if o.provider == .cloud {
            token = await Task.detached { CloudRestore.token() }.value
            guard token != nil else { say("Add a Replicate API token in Settings → AI to enhance in the cloud"); return }
        }
        await buildThumbnails(rels: rels)
        guard begin("enhance", "Enhancing \(rels.count) photo(s) \(o.provider == .mac ? "on this Mac" : "in the cloud")…", total: rels.count) else { return }
        if o.provider == .mac {
            do {
                try await RestoreModels.shared.ensure(Self.enhanceModelNames(o, strength: nil)) { msg in
                    await MainActor.run { self.job?.current = msg }
                }
            } catch {
                finish("Enhance stopped: \(error.localizedDescription)"); return
            }
        }
        let root = self.root
        let made = ResultBox2()
        let costs = AIResults()
        let notes = EnhanceNotes()
        let token2 = token
        let cancel = cancelToken
        await forEach(rels, width: o.provider == .cloud ? 2 : 1, name: { $0 }) { rel in
            let src = root.appendingPathComponent(rel)
            @Sendable func status(_ s: String) async { await MainActor.run { self.job?.current = "\((rel as NSString).lastPathComponent): \(s)" } }
            // 1. Plan.
            var plan: [String: Any]?
            if o.plan, let client {
                await status("Claude is planning…")
                let prev = ThumbnailCache.previewURL(root: root, rel: rel)
                if let jpg = ClaudeClient.jpeg(from: prev, maxPixel: 1200, quality: 0.85),
                   let cg = ImageDecode.decode(prev, maxPixel: nil) {
                    let focus = EnhanceAI.focusRect(cg)
                    var images = [ClaudeClient.ImagePart(label: "Whole photo:", jpeg: jpg)]
                    // A sharper look at the subject, straight from the RAW's full-size embedded JPEG.
                    if let full = ImageDecode.decode(src, maxPixel: nil) {
                        let sx = Double(full.width) / Double(cg.width)
                        let r = CGRect(x: focus.minX * sx, y: focus.minY * sx, width: focus.width * sx, height: focus.height * sx)
                        if let c = EnhanceAI.crop(full, around: r) { images.append(.init(label: "100% crop of the subject:", jpeg: c)) }
                    }
                    var prompt = "Plan the restoration of this photo."
                    if o.strength != .auto { prompt += " The photographer chose \(o.strength.rawValue) denoise." }
                    if !o.faces { prompt += " Face repair is turned off; set faces false." }
                    if let r = try? await client.structured(system: Self.withHouseStyle(EnhanceAI.planSystem), images: images,
                                                           prompt: prompt, schema: EnhanceAI.planSchema, effort: "low") {
                        plan = r.json
                        await costs.cost(r.usage)
                    }
                }
            }
            if plan?["verdict"] as? String == "skip" {
                await notes.add(rel, "skipped: \(plan?["reason"] as? String ?? "")")
                throw SyncError("Skipped — \(plan?["reason"] as? String ?? "nothing to restore")")
            }
            // 2. Base image: the camera's own full-size JPEG (exactly the colors you saw), or the RAW if asked,
            //    with the plan's tone fixes (no geometry, no extra noise reduction).
            await status(o.fromRAW ? "Developing the RAW…" : "Preparing the photo…")
            var recipe = EditRecipe()
            if o.look, let adj = plan?["adjust"] as? [String: Any],
               let d = try? JSONSerialization.data(withJSONObject: adj), let r = try? JSONDecoder().decode(EditRecipe.self, from: d) {
                recipe = r
            }
            recipe.noiseReduction = 0; recipe.sharpening = 0
            let base = try Self.enhanceBase(src, recipe: recipe.clamped(), fromRAW: o.fromRAW)
            // 3. Restore.
            let strength: EnhanceOptions.Strength = o.strength != .auto ? o.strength
                : EnhanceOptions.Strength(rawValue: plan?["denoise"] as? String ?? "medium") ?? .medium
            let useFaces = o.faces && (plan == nil || plan?["faces"] as? Bool == true)
            let faceAmount = min(0.9, max(0.3, plan?["face_amount"] as? Double ?? 0.7))
            var restored: CGImage
            if o.provider == .cloud, let token2 {
                restored = try await CloudRestore.restore(base, faces: useFaces, token: token2, status: status, cancelled: { cancel.cancelled })
            } else {
                let modelName = Self.enhanceModelNames(o, strength: strength).first { $0.hasPrefix("R5Restore") } ?? "R5Restore-Medium"
                let model = try RestoreModels.shared.model(modelName)
                var outScale = Double(o.upscale)
                if Double(base.width * base.height) * outScale * outScale > 100e6 { outScale = 1 }
                let t0 = Date()
                var lastPct = -1
                restored = try Restorer.restore(base, model: model, inputScale: o.quality == .fast ? 0.5 : 1, outputScale: outScale,
                                                progress: { p in
                    let pct = Int(p * 100)
                    if pct != lastPct, pct % 5 == 0 {
                        lastPct = pct
                        Task { await status("Restoring \(pct)%") }
                    }
                }, cancelled: { cancel.cancelled })
                // Remember this Mac's speed for estimates.
                let tiles = Double(base.width * base.height) * (o.quality == .fast ? 0.25 : 1) / Double(224 * 224)
                if tiles > 0 { SyncEngine.defaults.set(Date().timeIntervalSince(t0) * 1000 / tiles, forKey: "restoreTileMS") }
                if useFaces {
                    await status("Repairing faces…")
                    let faceModel = try RestoreModels.shared.model("R5Faces")
                    let r = try FaceRestorer.restore(restored, model: faceModel, amount: faceAmount, cancelled: { cancel.cancelled })
                    restored = r.image
                    await notes.add(rel, r.summary)
                }
            }
            // 4. Check.
            var verdict = "keep", why = ""
            if o.check, let client {
                await status("Claude is checking the result…")
                let baseAtOut = restored.width == base.width ? base : ThumbnailCache.resize(base, maxPixel: max(base.width, base.height))
                let focus = EnhanceAI.focusRect(restored)
                let sx = Double(baseAtOut.width) / Double(restored.width)
                var images: [ClaudeClient.ImagePart] = []
                if let a = EnhanceAI.jpeg(baseAtOut, maxPixel: 1000) { images.append(.init(label: "BEFORE (whole):", jpeg: a)) }
                if let b = EnhanceAI.jpeg(restored, maxPixel: 1000) { images.append(.init(label: "AFTER (whole):", jpeg: b)) }
                if let a = EnhanceAI.crop(baseAtOut, around: focus.applying(CGAffineTransform(scaleX: sx, y: sx))) {
                    images.append(.init(label: "BEFORE (100% crop):", jpeg: a))
                }
                if let b = EnhanceAI.crop(restored, around: focus) { images.append(.init(label: "AFTER (100% crop):", jpeg: b)) }
                if let r = try? await client.structured(system: EnhanceAI.checkSystem, images: images, prompt: "Keep, soften or reject?",
                                                       schema: EnhanceAI.checkSchema, effort: "low") {
                    verdict = r.json["verdict"] as? String ?? "keep"; why = r.json["reason"] as? String ?? ""
                    await costs.cost(r.usage)
                }
                if verdict == "reject" {
                    await notes.add(rel, "rejected by the check: \(why)")
                    throw SyncError("Not saved — Claude's check: \(why)")
                }
                if verdict == "soften", restored.width == base.width, let mixed = Self.blend(base, restored, 0.5) { restored = mixed }
            }
            // 5. Save as a new copy.
            await status("Saving…")
            let dir = src.deletingLastPathComponent().appendingPathComponent("Edits", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = Develop.nextFreeURL(dir: dir, base: src.deletingPathExtension().lastPathComponent, suffix: "enhanced", ext: o.format.ext)
            try Develop.write(restored, to: out, format: o.format, quality: 0.95, metadataFrom: src)
            var side: [String: Any] = ["original": rel, "kind": "enhance", "provider": o.provider.rawValue,
                                       "strength": strength.rawValue, "quality": o.quality.rawValue, "faces": useFaces, "base": o.fromRAW ? "raw" : "camera-jpeg",
                                       "check": verdict, "check_reason": why,
                                       "recipe": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe))) ?? [:],
                                       "created": ISO8601DateFormatter().string(from: Date())]
            if let plan { side["plan"] = plan }
            if o.provider == .cloud { side["cloud_model"] = CloudRestore.model }
            try JSONSerialization.data(withJSONObject: side, options: [.prettyPrinted, .sortedKeys])
                .write(to: out.deletingPathExtension().appendingPathExtension("json"))
            await made.add(rel, String(out.path.dropFirst(root.path.count + 1)))
            if verdict == "soften" { await notes.add(rel, "softened 50%: \(why)") }
        }
        for (rel, outRel) in await made.items { catalog.update(rel) { $0.edits.append(outRel) } }
        catalog.save(); revision += 1
        job?.costUSD = await costs.usd + (o.provider == .cloud ? Double(await made.items.count) * CloudRestore.estimateUSD : 0)
        for (rel, n) in await notes.all { log?.info("Enhance \(rel): \(n)") }
        let saved = await made.items.count
        let skipped = rels.count - saved
        finish(String(format: "Enhanced %d photo(s) → Edits/%@ (≈ $%.2f)", saved,
                      skipped > 0 ? " · \(skipped) skipped or rejected (see Activity)" : "", job?.costUSD ?? 0))
    }

    /// The starting image. For RAW files without `fromRAW`, the embedded full-size camera JPEG is used, with any tone
    /// fixes applied on top through the same develop pipeline (non-RAW path).
    nonisolated static func enhanceBase(_ src: URL, recipe: EditRecipe, fromRAW: Bool) throws -> CGImage {
        guard Develop.isRAW(src), !fromRAW, let embedded = ImageDecode.decode(src, maxPixel: nil),
              max(embedded.width, embedded.height) >= 3000 else {
            return try Develop.render(src, recipe: recipe, maxPixel: nil)
        }
        if recipe == EditRecipe() || recipe == { var r = EditRecipe(); r.noiseReduction = 0; r.sharpening = 0; return r }() {
            // Into a plain bitmap in the image's own color space (cropping/regions need real pixels).
            let space = embedded.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
            guard let b = Bitmap(width: embedded.width, height: embedded.height, space: space) else { throw SyncError("Out of memory") }
            b.ctx.draw(embedded, in: CGRect(x: 0, y: 0, width: embedded.width, height: embedded.height))
            guard let img = b.ctx.makeImage() else { throw SyncError("Out of memory") }
            return img
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("r5-enhance-\(UUID().uuidString).tif")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, "public.tiff" as CFString, 1, nil) else { throw SyncError("Couldn't stage the photo") }
        CGImageDestinationAddImage(dest, embedded, nil)
        guard CGImageDestinationFinalize(dest) else { throw SyncError("Couldn't stage the photo") }
        // Materialize now: the rendered image may still read the staged file, which is deleted on return.
        let developed = try Develop.render(tmp, recipe: recipe, maxPixel: nil)
        let space = developed.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let b = Bitmap(width: developed.width, height: developed.height, space: space) else { throw SyncError("Out of memory") }
        b.ctx.draw(developed, in: CGRect(x: 0, y: 0, width: developed.width, height: developed.height))
        guard let img = b.ctx.makeImage() else { throw SyncError("Out of memory") }
        return img
    }

    nonisolated static func blend(_ a: CGImage, _ b: CGImage, _ t: Double) -> CGImage? {
        guard let bm = Bitmap(width: a.width, height: a.height, space: a.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        bm.ctx.draw(a, in: CGRect(x: 0, y: 0, width: a.width, height: a.height))
        bm.ctx.setAlpha(CGFloat(t))
        bm.ctx.draw(b, in: CGRect(x: 0, y: 0, width: a.width, height: a.height))
        return bm.ctx.makeImage()
    }
}

actor EnhanceNotes {
    private(set) var all: [(String, String)] = []
    func add(_ rel: String, _ note: String) { all.append((rel, note)) }
}
