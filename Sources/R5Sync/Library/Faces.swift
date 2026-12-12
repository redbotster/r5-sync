import Foundation
import Vision
import CoreImage
import ImageIO

/// On-device "find this person": each face in a thumbnail is cropped and turned into a Vision feature print.
/// Prints for one person aren't separable enough to auto-cluster a whole shoot reliably, but ranking every face by
/// distance to a chosen face works well, so the UI offers "Photos of this person" from any photo.
struct FaceIndex: Codable {
    struct Face: Codable { var rel: String; var box: [Double]; var print: Data }
    var faces: [Face] = []
    var indexed: Set<String> = []
    /// Your names for faces: rel#index → name.
    var names: [String: String] = [:]

    static func url(_ meta: URL) -> URL { meta.appendingPathComponent("faces.json") }
    static func load(_ meta: URL) -> FaceIndex {
        (try? Data(contentsOf: url(meta))).flatMap { try? JSONDecoder().decode(FaceIndex.self, from: $0) } ?? FaceIndex()
    }
    func save(_ meta: URL) { try? JSONEncoder().encode(self).write(to: Self.url(meta), options: .atomic) }

    /// Faces in one image (normalized boxes, origin bottom-left as Vision reports them) with their feature prints.
    static func detect(thumbnail: URL) -> [(box: CGRect, print: Data)] {
        guard let src = CGImageSourceCreateWithURL(thumbnail as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: img).perform([req])
        let W = Double(img.width), H = Double(img.height)
        var out: [(CGRect, Data)] = []
        for f in (req.results ?? []) where f.boundingBox.width * f.boundingBox.height > 0.003 {
            // Pad the box so hair and jaw line help tell people apart.
            let b = f.boundingBox.insetBy(dx: -f.boundingBox.width * 0.25, dy: -f.boundingBox.height * 0.25)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            let crop = CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H).integral
            guard crop.width >= 24, let c = img.cropping(to: crop) else { continue }
            let fp = VNGenerateImageFeaturePrintRequest()
            try? VNImageRequestHandler(cgImage: c).perform([fp])
            if let o = fp.results?.first, let d = Curator.archive(o) { out.append((f.boundingBox, d)) }
        }
        return out
    }

    /// Every other photo ranked by its closest face to `face`; only reasonably close matches are returned.
    func similar(to face: Face, limit: Int = 300) -> [(rel: String, distance: Float)] {
        guard let anchor = Curator.unarchive(face.print) else { return [] }
        var best: [String: Float] = [:]
        for f in faces {
            guard let p = Curator.unarchive(f.print) else { continue }
            var d: Float = 0
            guard (try? anchor.computeDistance(&d, to: p)) != nil else { continue }
            if d < (best[f.rel] ?? .infinity) { best[f.rel] = d }
        }
        let ranked = best.sorted { $0.value < $1.value }
        guard ranked.count > 2 else { return ranked.map { ($0.key, $0.value) } }
        // Keep the close cluster: everything within the anchor's nearest-neighbour distance band.
        let ds = ranked.dropFirst().map(\.value)
        let cutoff = min(ds[ds.count / 4] * 1.15, (ds.first ?? 0) * 2.2 + 0.05)
        return ranked.filter { $0.value <= max(cutoff, 0.0001) || $0.key == face.rel }.prefix(limit).map { ($0.key, $0.value) }
    }
}
