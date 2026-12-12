import AVFoundation
import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// Fast cached copies for browsing and analysis. They live in <library>/.r5sync/{thumbs,previews}/
/// and are built from the full-size JPEG the camera embeds in each RAW (≈0.3 s per photo), so the
/// originals are never decoded or touched. Edits and exports always render from the original.
enum ThumbnailCache {
    static let thumbSize = 400
    static let previewSize = 1600

    static func thumbURL(root: URL, rel: String) -> URL {
        Catalog.metaDir(for: root).appendingPathComponent("thumbs").appendingPathComponent(rel + ".jpg")
    }
    static func previewURL(root: URL, rel: String) -> URL {
        Catalog.metaDir(for: root).appendingPathComponent("previews").appendingPathComponent(rel + ".jpg")
    }

    static func exists(root: URL, rel: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: thumbURL(root: root, rel: rel).path) && fm.fileExists(atPath: previewURL(root: root, rel: rel).path)
    }

    /// Builds both cache images for one original. Safe to call from any thread.
    static func build(root: URL, rel: String, force: Bool = false) throws {
        if !force && exists(root: root, rel: rel) { return }
        let src = root.appendingPathComponent(rel)
        if Catalog.isVideo(rel) {
            // Poster frame ~1 s in (or the first frame of a short clip).
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: src))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: previewSize, height: previewSize)
            let frame = (try? gen.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil))
                ?? (try? gen.copyCGImage(at: .zero, actualTime: nil))
            guard let frame else { throw SyncError("No poster frame for \(rel)") }
            try write(frame, to: previewURL(root: root, rel: rel), quality: 0.85)
            try write(resize(frame, maxPixel: thumbSize), to: thumbURL(root: root, rel: rel), quality: 0.8)
            return
        }
        guard let source = CGImageSourceCreateWithURL(src as CFURL, nil) else { throw SyncError("Can't open \(rel)") }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,   // use the embedded preview when there is one
            kCGImageSourceThumbnailMaxPixelSize: previewSize,
            kCGImageSourceCreateThumbnailWithTransform: true,       // apply EXIF orientation
        ]
        guard var preview = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            throw SyncError("No preview for \(rel)")
        }
        // Some files only embed a tiny thumbnail; fall back to decoding the image itself.
        if max(preview.width, preview.height) < previewSize / 2 {
            var o = opts; o[kCGImageSourceCreateThumbnailFromImageAlways] = true
            if let full = CGImageSourceCreateThumbnailAtIndex(source, 0, o as CFDictionary) { preview = full }
        }
        try write(preview, to: previewURL(root: root, rel: rel), quality: 0.85)
        try write(resize(preview, maxPixel: thumbSize), to: thumbURL(root: root, rel: rel), quality: 0.8)
    }

    static func resize(_ img: CGImage, maxPixel: Int) -> CGImage {
        let scale = Double(maxPixel) / Double(max(img.width, img.height))
        guard scale < 1 else { return img }
        let w = Int(Double(img.width) * scale), h = Int(Double(img.height) * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? img
    }

    static func write(_ img: CGImage, to url: URL, quality: Double) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw SyncError("Can't write \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw SyncError("Can't write \(url.lastPathComponent)") }
    }

    static func loadCG(_ url: URL) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(s, 0, nil)
    }
}
