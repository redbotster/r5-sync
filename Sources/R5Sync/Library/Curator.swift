import Foundation
import Vision
import CoreGraphics
import Accelerate

/// On-device photo analysis and curation (Vision framework + pixel statistics). Free, private, fast.
/// Works on the cached 1600 px preview; originals are never read here.
enum Curator {

    struct Measured {
        let analysis: PhotoAnalysis
        let featurePrint: VNFeaturePrintObservation?
    }

    // MARK: Per-photo analysis

    static func analyze(previewURL: URL) throws -> Measured {
        guard let img = ThumbnailCache.loadCG(previewURL) else { throw SyncError("Missing preview") }
        let handler = VNImageRequestHandler(cgImage: img, options: [:])

        let faces = VNDetectFaceCaptureQualityRequest()
        let saliency = VNGenerateObjectnessBasedSaliencyImageRequest()
        let print = VNGenerateImageFeaturePrintRequest()
        let classify = VNClassifyImageRequest()
        var requests: [VNRequest] = [faces, saliency, print, classify]
        var aesthetics: VNRequest?
        if #available(macOS 15.0, *) {
            let a = VNCalculateImageAestheticsScoresRequest()
            aesthetics = a
            requests.append(a)
        }
        try handler.perform(requests)

        let faceObs = (faces.results ?? []).filter { $0.boundingBox.width * $0.boundingBox.height > 0.002 }
        var focusBoxes = faceObs.map { $0.boundingBox.insetBy(dx: -$0.boundingBox.width * 0.15, dy: -$0.boundingBox.height * 0.15) }
        if focusBoxes.isEmpty {
            let salient = (saliency.results?.first?.salientObjects ?? []).map(\.boundingBox)
            focusBoxes = salient.filter { $0.width * $0.height > 0.01 }
        }
        if focusBoxes.isEmpty { focusBoxes = [CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)] }

        var aestheticScore: Double?
        var utility = false
        if #available(macOS 15.0, *), let a = aesthetics as? VNCalculateImageAestheticsScoresRequest,
           let obs = a.results?.first {
            aestheticScore = Double(obs.overallScore)
            utility = obs.isUtility
        }

        let stats = PixelStats(img)
        let half = PixelStats(ThumbnailCache.resize(img, maxPixel: max(img.width, img.height) / 2))
        let whole = half.edgeStrength(in: nil)
        // Sharpest of the focus regions: a photo is sharp if its subject is.
        let focus = focusBoxes.map { half.edgeStrength(in: $0) }.max() ?? whole

        let qualities = faceObs.compactMap { $0.faceCaptureQuality.map(Double.init) }
        let analysis = PhotoAnalysis(
            version: PhotoAnalysis.currentVersion,
            sharpness: whole, focusSharpness: focus,
            meanLuma: stats.meanLuma, clippedHighlights: stats.clippedHighlights, crushedShadows: stats.crushedShadows,
            aesthetic: aestheticScore, isUtility: utility,
            faceCount: faceObs.count, faceQuality: qualities.isEmpty ? nil : qualities.reduce(0, +) / Double(qualities.count),
            tags: (classify.results ?? []).filter { $0.confidence > 0.3 }.prefix(8).map { $0.identifier.replacingOccurrences(of: "_", with: " ") })
        return Measured(analysis: analysis, featurePrint: print.results?.first)
    }

    // MARK: Batch decisions

    /// Sharpness is log(1 + 99.5th-percentile squared gradient) over the subject, at half preview resolution.
    /// Calibrated on a dim, high-ISO stage shoot: clearly soft frames ≈ 7.7–8.0, acceptably sharp ≥ 8.3.
    struct Thresholds {
        /// Blurry when this far below the sharpest frame of the same burst / moment…
        var blurBelowGroupBest = 0.6
        /// …and below this absolute level (a slightly softer frame of a very sharp burst is still fine).
        var blurCeiling = 8.6
        /// Single frames (no burst to compare with) are blurry below this.
        var blurSingle = 8.05
        /// Anything below this is blurry regardless.
        var blurFloor = 7.4
        /// Near-duplicate distance between consecutive frames (Vision feature print).
        var similarDistance: Float = 0.55
        var burstSeconds: TimeInterval = 2
        var similarWindowSeconds: TimeInterval = 90
    }

    struct Decision { var verdict: AutoVerdict; var score: Double; var group: Int }

    /// Groups bursts/near-duplicates, scores each frame and picks winners. `items` must be sorted by time.
    static func decide(_ items: [(rel: String, date: Date?, a: PhotoAnalysis, fp: VNFeaturePrintObservation?)],
                       t: Thresholds = Thresholds(), taste: TasteModel? = nil) -> [String: Decision] {
        guard !items.isEmpty else { return [:] }
        let focusValues = items.map(\.a.focusSharpness).sorted()
        let median = focusValues[focusValues.count / 2]

        func score(_ a: PhotoAnalysis) -> Double {
            let f = TasteModel.features(a, median: median)
            let base = max(0, min(100, 100 * (0.45 * f[0] + 0.35 * f[1] + 0.2 * f[2]) - 30 * f[3]))
            // Blend in what the photographer actually keeps, once there's enough of their own flags to learn from.
            if let taste, taste.usable { return 0.4 * base + 0.6 * 100 * taste.probability(f) }
            return base
        }

        func hideReason(_ a: PhotoAnalysis, groupBest: Double, groupSize: Int) -> AutoVerdict? {
            if a.isUtility { return .utility }
            // Only truly unrecoverable frames: essentially black, or blown out over half the frame.
            // (Dark stage / night shots are legitimate — the RAW has plenty of shadow room.)
            if a.meanLuma < 0.015 || a.meanLuma > 0.97 || a.clippedHighlights > 0.5 { return .badExposure }
            if a.meanLuma < 0.035 && a.focusSharpness < t.blurFloor { return .badExposure }
            if a.focusSharpness < t.blurFloor { return .blurry }
            if groupSize > 1 {
                if a.focusSharpness < groupBest - t.blurBelowGroupBest && a.focusSharpness < t.blurCeiling { return .blurry }
            } else if a.focusSharpness < t.blurSingle {
                return .blurry
            }
            return nil
        }

        // Group consecutive frames.
        var groups: [[Int]] = [[0]]
        for i in 1..<items.count {
            let prev = items[i - 1], cur = items[i]
            let dt = (cur.date ?? .distantPast).timeIntervalSince(prev.date ?? .distantPast)
            var same = dt >= 0 && dt <= t.burstSeconds
            if !same, dt >= 0, dt <= t.similarWindowSeconds, let a = prev.fp, let b = cur.fp {
                var d: Float = 99
                if (try? a.computeDistance(&d, to: b)) != nil, d < t.similarDistance { same = true }
            }
            if same { groups[groups.count - 1].append(i) } else { groups.append([i]) }
        }

        var out: [String: Decision] = [:]
        var winners: [(rel: String, score: Double)] = []
        for (gid, g) in groups.enumerated() {
            let groupBest = g.map { items[$0].a.focusSharpness }.max() ?? 0
            let scored = g.map { (i: $0, s: score(items[$0].a), hide: hideReason(items[$0].a, groupBest: groupBest, groupSize: g.count)) }
            let visible = scored.filter { $0.hide == nil }.sorted { $0.s > $1.s }
            for x in scored {
                let verdict: AutoVerdict
                if let h = x.hide { verdict = h }
                else if g.count == 1 { verdict = .keep }
                else if x.i == visible.first?.i { verdict = .groupPick }
                else { verdict = .similar }
                out[items[x.i].rel] = Decision(verdict: verdict, score: x.s, group: gid)
            }
            if let best = visible.first { winners.append((items[best.i].rel, best.s)) }
        }
        // Best of set: the top ~10% of group winners (at least 3, at most 25).
        let nBest = min(25, max(3, winners.count / 10))
        for w in winners.sorted(by: { $0.score > $1.score }).prefix(nBest) { out[w.rel]?.verdict = .best }
        return out
    }

    static func archive(_ fp: VNFeaturePrintObservation) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: fp, requiringSecureCoding: true)
    }
    static func unarchive(_ d: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: d)
    }
}

/// Grayscale pixel statistics: exposure histogram and Laplacian-variance sharpness.
struct PixelStats {
    let width: Int, height: Int
    let pixels: [UInt8]
    let meanLuma: Double
    let clippedHighlights: Double
    let crushedShadows: Double

    init(_ img: CGImage) {
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h)
        if let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var sum = 0, hi = 0, lo = 0
        for p in buf { sum += Int(p); if p >= 250 { hi += 1 } else if p <= 4 { lo += 1 } }
        let n = Double(max(1, buf.count))
        width = w; height = h; pixels = buf
        meanLuma = Double(sum) / n / 255
        clippedHighlights = Double(hi) / n
        crushedShadows = Double(lo) / n
    }

    /// log(1 + 99.5th percentile of squared gradient magnitude) over a Vision-normalized rect (bottom-left origin).
    /// Robust to shallow depth of field and dim scenes: it asks "is anything in the subject crisp?".
    func edgeStrength(in normRect: CGRect?) -> Double {
        var x0 = 1, y0 = 1, x1 = width - 1, y1 = height - 1
        if let r = normRect?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)), !r.isNull {
            x0 = max(1, Int(r.minX * Double(width)))
            x1 = min(width - 1, Int(r.maxX * Double(width)))
            y0 = max(1, Int((1 - r.maxY) * Double(height)))
            y1 = min(height - 1, Int((1 - r.minY) * Double(height)))
        }
        guard x1 - x0 > 8, y1 - y0 > 8 else { return 0 }
        var hist = [Int](repeating: 0, count: 4096)   // squared gradient, bucketed (max 2·255² ≈ 130k → /32)
        var n = 0
        pixels.withUnsafeBufferPointer { p in
            for y in y0..<y1 {
                let row = y * width
                for x in x0..<x1 {
                    let gx = Int(p[row + x + 1]) - Int(p[row + x - 1])
                    let gy = Int(p[row + width + x]) - Int(p[row - width + x])
                    hist[min(4095, (gx * gx + gy * gy) / 32)] += 1
                    n += 1
                }
            }
        }
        var target = Int(Double(n) * 0.005), bucket = 4095
        while bucket > 0 && target > 0 { target -= hist[bucket]; if target > 0 { bucket -= 1 } }
        return log(1 + Double(bucket * 32 + 16))
    }

    /// log(1 + variance of the 3×3 Laplacian) over a Vision-normalized rect (bottom-left origin), or the whole image.
    func logLaplacianVariance(in normRect: CGRect?) -> Double {
        var x0 = 1, y0 = 1, x1 = width - 1, y1 = height - 1
        if let r = normRect?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)), !r.isNull {
            x0 = max(1, Int(r.minX * Double(width)))
            x1 = min(width - 1, Int(r.maxX * Double(width)))
            y0 = max(1, Int((1 - r.maxY) * Double(height)))   // flip to top-left
            y1 = min(height - 1, Int((1 - r.minY) * Double(height)))
        }
        guard x1 - x0 > 8, y1 - y0 > 8 else { return 0 }
        var sum = 0.0, sumSq = 0.0, n = 0.0
        pixels.withUnsafeBufferPointer { p in
            for y in y0..<y1 {
                let row = y * width
                for x in x0..<x1 {
                    let c = Int(p[row + x]) * 4
                    let lap = Double(c - Int(p[row + x - 1]) - Int(p[row + x + 1]) - Int(p[row - width + x]) - Int(p[row + width + x]))
                    sum += lap; sumSq += lap * lap; n += 1
                }
            }
        }
        let mean = sum / n
        return log(1 + max(0, sumSq / n - mean * mean))
    }
}


/// A tiny logistic-regression model of the photographer's taste, trained on their own picks (1) and hides (0).
/// Features are the same on-device measurements the default score uses, so it simply re-weights them.
struct TasteModel: Codable {
    var weights: [Double]
    var bias: Double
    var positives: Int
    var negatives: Int
    var trained: Date

    var usable: Bool { positives >= 8 && negatives >= 8 }

    /// [aesthetic 0…1, subject sharpness vs. batch 0…1, face quality 0…1, exposure problems 0…1, has faces, brightness]
    static func features(_ a: PhotoAnalysis, median: Double) -> [Double] {
        let aes = ((a.aesthetic ?? 0) + 1) / 2
        let sharp = 1 / (1 + exp(-(a.focusSharpness - median) / 0.4))
        let face = a.faceQuality ?? aes
        let exposure = min(1, a.clippedHighlights * 1.5 + max(0, a.crushedShadows - 0.2))
        return [aes, sharp, face, exposure, a.faceCount > 0 ? 1 : 0, a.meanLuma]
    }

    func probability(_ x: [Double]) -> Double {
        let z = zip(weights, x).reduce(bias) { $0 + $1.0 * $1.1 }
        return 1 / (1 + exp(-z))
    }

    /// Fits on labeled examples (balanced class weights, L2), or nil without enough of both kinds.
    static func train(_ examples: [(x: [Double], keep: Bool)]) -> TasteModel? {
        let pos = examples.filter(\.keep).count, neg = examples.count - pos
        guard pos >= 8, neg >= 8 else { return nil }
        let n = examples.first?.x.count ?? 0
        var w = [Double](repeating: 0, count: n), b = 0.0
        let wPos = Double(examples.count) / (2 * Double(pos)), wNeg = Double(examples.count) / (2 * Double(neg))
        for _ in 0..<800 {
            var gw = [Double](repeating: 0, count: n), gb = 0.0
            for e in examples {
                let z = zip(w, e.x).reduce(b) { $0 + $1.0 * $1.1 }
                let p = 1 / (1 + exp(-z))
                let err = (p - (e.keep ? 1 : 0)) * (e.keep ? wPos : wNeg)
                for i in 0..<n { gw[i] += err * e.x[i] }
                gb += err
            }
            let m = Double(examples.count)
            for i in 0..<n { w[i] -= 0.5 * (gw[i] / m + 0.01 * w[i]) }
            b -= 0.5 * gb / m
        }
        return TasteModel(weights: w, bias: b, positives: pos, negatives: neg, trained: Date())
    }

    static var saved: TasteModel? {
        get { SyncEngine.defaults.data(forKey: "tasteModel").flatMap { try? JSONDecoder().decode(TasteModel.self, from: $0) } }
        set { SyncEngine.defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "tasteModel") }
    }
}
