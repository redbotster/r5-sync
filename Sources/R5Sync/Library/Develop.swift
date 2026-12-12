import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import Vision

/// A non-destructive set of adjustments, relative to the camera's as-shot rendering.
/// All values are 0 for "no change". This is what AI edits produce (and what gets saved next to
/// each edited copy as JSON, so an edit can be inspected, tweaked and re-rendered).
struct EditRecipe: Codable, Equatable {
    var exposure: Double = 0        // EV, −3…+3
    var temperature: Double = 0     // Kelvin shift, −3000…+3000 (positive = warmer)
    var tint: Double = 0            // −100…+100 (positive = magenta)
    var contrast: Double = 0        // −100…+100
    var highlights: Double = 0      // −100…+100 (negative recovers highlights)
    var shadows: Double = 0         // −100…+100 (positive lifts shadows)
    var whites: Double = 0          // −100…+100
    var blacks: Double = 0          // −100…+100
    var vibrance: Double = 0        // −100…+100
    var saturation: Double = 0      // −100…+100
    var clarity: Double = 0         // 0…100 (local contrast)
    var sharpening: Double = 0      // 0…100
    var noiseReduction: Double = 0  // 0…100
    var vignette: Double = 0        // 0…100 (darken edges)
    var straighten: Double = 0      // degrees, −15…+15 (positive = rotate counter-clockwise)
    var crop: CropRect = .full      // normalized, origin top-left
    // Subject-aware (local) adjustments. The subject mask comes from Vision (people and foreground objects).
    var subjectExposure: Double = 0     // EV, −2…+2, applied to the subject only
    var backgroundExposure: Double = 0  // EV, −2…+2, applied to everything else
    var backgroundSaturation: Double = 0 // −100…+100 for the background (e.g. tame a colored crowd)
    var backgroundBlur: Double = 0      // 0…100, soften a busy background
    var backgroundNoiseReduction: Double = 0 // 0…100, clean up a noisy dark background without softening the subject
    var skinSmoothing: Double = 0       // 0…100, gentle smoothing on faces only
    var hasLocal: Bool {
        subjectExposure != 0 || backgroundExposure != 0 || backgroundSaturation != 0 || backgroundBlur != 0 || backgroundNoiseReduction != 0
    }

    /// The same look without this photo's crop and straightening (for pasting onto other photos).
    var withoutGeometry: EditRecipe { var r = self; r.crop = .full; r.straighten = 0; return r }

    struct CropRect: Codable, Equatable {
        var x: Double, y: Double, width: Double, height: Double
        static let full = CropRect(x: 0, y: 0, width: 1, height: 1)
        var isFull: Bool { x <= 0.001 && y <= 0.001 && width >= 0.999 && height >= 0.999 }
    }

    init() {}

    /// Missing keys default to 0 / full frame, so partial recipes ({"exposure": 0.5}) are valid.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func d(_ k: CodingKeys) -> Double { (try? c.decodeIfPresent(Double.self, forKey: k)) .flatMap { $0 } ?? 0 }
        exposure = d(.exposure); temperature = d(.temperature); tint = d(.tint); contrast = d(.contrast)
        highlights = d(.highlights); shadows = d(.shadows); whites = d(.whites); blacks = d(.blacks)
        vibrance = d(.vibrance); saturation = d(.saturation); clarity = d(.clarity); sharpening = d(.sharpening)
        noiseReduction = d(.noiseReduction); vignette = d(.vignette); straighten = d(.straighten)
        subjectExposure = d(.subjectExposure); backgroundExposure = d(.backgroundExposure)
        backgroundSaturation = d(.backgroundSaturation); backgroundBlur = d(.backgroundBlur)
        backgroundNoiseReduction = d(.backgroundNoiseReduction); skinSmoothing = d(.skinSmoothing)
        crop = (try? c.decodeIfPresent(CropRect.self, forKey: .crop)).flatMap { $0 } ?? .full
    }

    /// Clamps everything into the documented ranges (AI output is validated through this).
    func clamped() -> EditRecipe {
        func c(_ v: Double, _ lo: Double, _ hi: Double) -> Double { v.isFinite ? min(max(v, lo), hi) : 0 }
        var r = self
        r.exposure = c(exposure, -3, 3); r.temperature = c(temperature, -3000, 3000); r.tint = c(tint, -100, 100)
        r.contrast = c(contrast, -100, 100); r.highlights = c(highlights, -100, 100); r.shadows = c(shadows, -100, 100)
        r.whites = c(whites, -100, 100); r.blacks = c(blacks, -100, 100); r.vibrance = c(vibrance, -100, 100)
        r.saturation = c(saturation, -100, 100); r.clarity = c(clarity, 0, 100); r.sharpening = c(sharpening, 0, 100)
        r.noiseReduction = c(noiseReduction, 0, 100); r.vignette = c(vignette, 0, 100); r.straighten = c(straighten, -15, 15)
        r.subjectExposure = c(subjectExposure, -2, 2); r.backgroundExposure = c(backgroundExposure, -2, 2)
        r.backgroundSaturation = c(backgroundSaturation, -100, 100); r.backgroundBlur = c(backgroundBlur, 0, 100)
        r.backgroundNoiseReduction = c(backgroundNoiseReduction, 0, 100); r.skinSmoothing = c(skinSmoothing, 0, 100)
        var k = crop
        k.x = c(k.x, 0, 0.95); k.y = c(k.y, 0, 0.95)
        k.width = c(k.width, 0.05, 1 - k.x); k.height = c(k.height, 0.05, 1 - k.y)
        r.crop = k
        return r
    }
}

enum OutputFormat: String, Codable, CaseIterable, Identifiable {
    case jpeg, heic
    var id: String { rawValue }
    var ext: String { self == .jpeg ? "jpg" : "heic" }
    var uti: CFString { (self == .jpeg ? UTType.jpeg : UTType.heic).identifier as CFString }
}

enum Develop {
    static let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false,
    ])
    static let outputSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    static func isRAW(_ url: URL) -> Bool { Catalog.rawExtensions.contains(url.pathExtension.lowercased()) }

    /// Renders the original with a recipe. `maxPixel` limits the long edge (nil = full resolution).
    static func render(_ url: URL, recipe raw: EditRecipe, maxPixel: Int?) throws -> CGImage {
        let r = raw.clamped()
        var img: CIImage
        if isRAW(url), let f = CIRAWFilter(imageURL: url) {
            let native = max(f.nativeSize.width, f.nativeSize.height)
            if let m = maxPixel, native > 0, Double(m) < native { f.scaleFactor = Float(Double(m) / native) }
            f.exposure += Float(r.exposure)
            f.neutralTemperature += Float(r.temperature)
            f.neutralTint += Float(r.tint)
            if f.isLensCorrectionSupported { f.isLensCorrectionEnabled = true }   // distortion/vignetting from lens profile
            if f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = Float(r.noiseReduction / 100) }
            guard let out = f.outputImage else { throw SyncError("Couldn't decode RAW \(url.lastPathComponent)") }
            img = out
            // Start from the camera's own color rendition (what Claude and the user saw), not macOS's
            // interpretation of the as-shot white balance, which can be far off under stage lighting.
            if let g = cameraMatch(url) {
                img = img.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: g.r, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: g.g, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: g.b, w: 0),
                ])
            }
        } else {
            guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
                throw SyncError("Couldn't open \(url.lastPathComponent)")
            }
            img = ci
            if let m = maxPixel {
                let s = Double(m) / max(img.extent.width, img.extent.height)
                if s < 1 { img = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1]) }
            }
            if r.exposure != 0 { img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: r.exposure]) }
            if r.temperature != 0 || r.tint != 0 {
                img = img.applyingFilter("CITemperatureAndTint", parameters: [
                    "inputNeutral": CIVector(x: 6500, y: 0),
                    "inputTargetNeutral": CIVector(x: 6500 - r.temperature, y: -r.tint),   // verified: +temp warms, +tint → magenta
                ])
            }
            if r.noiseReduction > 0 {
                img = img.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.02 * r.noiseReduction / 100, "inputSharpness": 0.4])
            }
        }
        img = applyTone(img, r)
        if r.hasLocal { img = applyLocal(img, r) }
        if r.skinSmoothing > 0 { img = applySkin(img, amount: r.skinSmoothing / 100) }
        img = applyGeometry(img, r)
        guard let cg = context.createCGImage(img, from: img.extent.integral, format: .RGBA8, colorSpace: outputSpace) else {
            throw SyncError("Render failed for \(url.lastPathComponent)")
        }
        return cg
    }

    static func applyTone(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        var img = input
        if r.highlights < 0 || r.shadows != 0 {
            img = img.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 1 + min(r.highlights, 0) / 100,   // 1 = unchanged, 0 = full recovery
                "inputShadowAmount": r.shadows / 100,
                "inputRadius": 10,
            ])
        }
        let hiBoost = max(r.highlights, 0) / 100
        if r.whites != 0 || r.blacks != 0 || hiBoost > 0 {
            let b = r.blacks / 100, w = r.whites / 100
            let p0 = b >= 0 ? CIVector(x: 0, y: 0.08 * b) : CIVector(x: 0.08 * -b, y: 0)
            let p4 = w >= 0 ? CIVector(x: 1 - 0.08 * w, y: 1) : CIVector(x: 1, y: 1 - 0.08 * -w)
            func lerp(_ t: Double) -> CIVector {
                CIVector(x: p0.x + (p4.x - p0.x) * t, y: p0.y + (p4.y - p0.y) * t)
            }
            var p3 = lerp(0.75)
            if hiBoost > 0 { p3 = CIVector(x: p3.x, y: min(p4.y, p3.y + 0.06 * hiBoost)) }
            img = img.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": p0, "inputPoint1": lerp(0.25), "inputPoint2": lerp(0.5), "inputPoint3": p3, "inputPoint4": p4,
            ])
        }
        if r.contrast != 0 || r.saturation != 0 {
            img = img.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1 + r.contrast / 250,
                kCIInputSaturationKey: 1 + r.saturation / 100,
                kCIInputBrightnessKey: 0,
            ])
        }
        if r.vibrance != 0 { img = img.applyingFilter("CIVibrance", parameters: ["inputAmount": r.vibrance / 100]) }
        let longEdge = max(img.extent.width, img.extent.height)
        if r.clarity > 0 {
            img = img.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: longEdge / 150, kCIInputIntensityKey: 0.6 * r.clarity / 100,
            ])
        }
        if r.sharpening > 0 {
            img = img.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: 0.8 * r.sharpening / 100, kCIInputRadiusKey: max(1, longEdge / 3000),
            ])
        }
        if r.vignette > 0 {
            let ext = img.extent
            img = img.applyingFilter("CIVignetteEffect", parameters: [
                kCIInputCenterKey: CIVector(x: ext.midX, y: ext.midY),
                kCIInputRadiusKey: hypot(ext.width, ext.height) / 2,
                kCIInputIntensityKey: 0.8 * r.vignette / 100,
                "inputFalloff": 0.6,
            ]).cropped(to: ext)
        }
        return img
    }

    /// Soft mask of the main subject(s) at the image's extent (white = subject), or nil if none found.
    static func subjectMask(for img: CIImage) -> CIImage? {
        let ext = img.extent
        let scale = min(1, 1024 / max(ext.width, ext.height))
        let small = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(small, from: small.extent.integral, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        let handler = VNImageRequestHandler(cgImage: cg)
        var maskBuffer: CVPixelBuffer?
        let fg = VNGenerateForegroundInstanceMaskRequest()
        if (try? handler.perform([fg])) != nil, let obs = fg.results?.first, !obs.allInstances.isEmpty {
            maskBuffer = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
        }
        if maskBuffer == nil {
            let person = VNGeneratePersonSegmentationRequest()
            person.qualityLevel = .accurate
            if (try? handler.perform([person])) != nil { maskBuffer = person.results?.first?.pixelBuffer }
        }
        guard let mb = maskBuffer else { return nil }
        var mask = CIImage(cvPixelBuffer: mb)
        mask = mask.transformed(by: CGAffineTransform(scaleX: ext.width / mask.extent.width, y: ext.height / mask.extent.height))
            .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
        // Feather the edge so local adjustments don't leave halos.
        return mask.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(ext.width, ext.height) / 400])
            .cropped(to: ext)
    }

    static func applyLocal(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        guard let mask = subjectMask(for: input) else { return input }
        let ext = input.extent
        var subject = input, background = input
        if r.subjectExposure != 0 { subject = subject.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: r.subjectExposure]) }
        if r.backgroundExposure != 0 { background = background.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: r.backgroundExposure]) }
        if r.backgroundSaturation != 0 {
            background = background.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + r.backgroundSaturation / 100])
        }
        if r.backgroundNoiseReduction > 0 {
            let a = r.backgroundNoiseReduction / 100
            background = background.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.05 * a, "inputSharpness": 0.2])
                .applyingFilter("CIMedianFilter").cropped(to: ext)
        }
        if r.backgroundBlur > 0 {
            background = background.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(ext.width, ext.height) / 150 * r.backgroundBlur / 100])
                .cropped(to: ext)
        }
        return subject.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background, kCIInputMaskImageKey: mask])
            .cropped(to: ext)
    }

    /// Gentle smoothing inside soft ellipses around detected faces; eyes and hair edges stay mostly crisp
    /// because the mask fades out toward the face's edge.
    static func applySkin(_ input: CIImage, amount: Double) -> CIImage {
        let ext = input.extent
        let scale = min(1, 1024 / max(ext.width, ext.height))
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(small, from: small.extent.integral, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return input }
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: cg).perform([req])
        let faces = (req.results ?? []).map(\.boundingBox)
        guard !faces.isEmpty else { return input }
        var mask = CIImage(color: .black).cropped(to: ext)
        for f in faces {
            let c = CIVector(x: ext.minX + f.midX * ext.width, y: ext.minY + f.midY * ext.height)
            let w = max(f.width * ext.width, f.height * ext.height)
            let blob = CIFilter(name: "CIRadialGradient", parameters: [
                kCIInputCenterKey: c, "inputRadius0": w * 0.35, "inputRadius1": w * 0.7,
                "inputColor0": CIColor(red: amount * 0.85, green: amount * 0.85, blue: amount * 0.85),
                "inputColor1": CIColor.black,
            ])?.outputImage?.cropped(to: ext)
            if let blob { mask = blob.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask]) }
        }
        let longEdge = max(ext.width, ext.height)
        let smooth = input.clampedToExtent()
            .applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.08, "inputSharpness": 0])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: longEdge / 2500])
            .cropped(to: ext)
        return smooth.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: input, kCIInputMaskImageKey: mask])
            .cropped(to: ext)
    }

    /// Degrees to straighten so the detected horizon is level (nil if Vision finds no clear horizon).
    static func levelAngle(_ previewURL: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(previewURL as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                                                                    kCGImageSourceThumbnailMaxPixelSize: 1024,
                                                                    kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        let req = VNDetectHorizonRequest()
        try? VNImageRequestHandler(cgImage: cg).perform([req])
        guard let h = req.results?.first else { return nil }
        let deg = Double(h.angle) * 180 / .pi   // verified: a photo rotated +5° reads ≈ −4.5°, so straighten by this
        return abs(deg) < 0.2 || abs(deg) > 15 ? nil : (deg * 10).rounded() / 10
    }

    private static func applyGeometry(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        var img = input
        let original = img.extent
        if abs(r.straighten) > 0.05 {
            // CIStraightenFilter rotates and scales up so no empty corners are visible.
            img = img.applyingFilter("CIStraightenFilter", parameters: [kCIInputAngleKey: r.straighten * .pi / 180])
                .cropped(to: original)
        }
        if !r.crop.isFull {
            let e = img.extent
            let rect = CGRect(x: e.minX + r.crop.x * e.width,
                              y: e.minY + (1 - r.crop.y - r.crop.height) * e.height,   // top-left → Core Image's bottom-left
                              width: r.crop.width * e.width,
                              height: r.crop.height * e.height).integral
            img = img.cropped(to: rect)
        }
        return img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    }

    /// Fast resize using the camera's embedded full-size JPEG (what you saw on the back of the camera).
    private static let matchLock = NSLock()
    nonisolated(unsafe) private static var matchCache: [String: (r: Double, g: Double, b: Double)] = [:]

    /// Per-channel linear gains that make the default RAW render match the camera JPEG's average color
    /// and brightness. Cached per file; nil if there is no usable embedded JPEG.
    static func cameraMatch(_ url: URL) -> (r: Double, g: Double, b: Double)? {
        matchLock.lock(); let cached = matchCache[url.path]; matchLock.unlock()
        if let cached { return cached }
        guard let jpg = try? embeddedPreview(url, maxPixel: 512), max(jpg.width, jpg.height) >= 256,
              let f = CIRAWFilter(imageURL: url) else { return nil }
        let native = max(f.nativeSize.width, f.nativeSize.height)
        if native > 0 { f.scaleFactor = Float(min(1, 512 / native)) }
        guard let raw = f.outputImage else { return nil }
        func mean(_ img: CIImage) -> [Double] {
            let avg = img.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: img.extent)])
            var px = [Float](repeating: 0, count: 4)
            context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
            return px.prefix(3).map { Double($0) }
        }
        let a = mean(raw), b = mean(CIImage(cgImage: jpg))
        guard a.allSatisfy({ $0 > 0.002 }), b.allSatisfy({ $0 > 0.002 }) else { return nil }
        func c(_ v: Double) -> Double { min(max(v, 0.25), 4) }
        let g = (r: c(b[0] / a[0]), g: c(b[1] / a[1]), b: c(b[2] / a[2]))
        matchLock.lock(); matchCache[url.path] = g; matchLock.unlock()
        return g
    }

    static func embeddedPreview(_ url: URL, maxPixel: Int?) throws -> CGImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw SyncError("Can't open \(url.lastPathComponent)") }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel ?? 100_000,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw SyncError("No embedded image in \(url.lastPathComponent)")
        }
        return img
    }

    /// Writes an image, carrying over the original's EXIF/GPS/TIFF metadata (orientation reset, since
    /// pixels are already upright).
    static func write(_ img: CGImage, to url: URL, format: OutputFormat, quality: Double, metadataFrom original: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var props: [CFString: Any] = [:]
        if let src = CGImageSourceCreateWithURL(original as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary,
                        kCGImagePropertyExifAuxDictionary, kCGImagePropertyIPTCDictionary] {
                if let v = p[key] { props[key] = v }
            }
            if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                props[kCGImagePropertyTIFFDictionary] = tiff
            }
        }
        props[kCGImagePropertyOrientation] = 1
        props[kCGImageDestinationLossyCompressionQuality] = quality
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".partial-\(UUID().uuidString).\(format.ext)")
        defer { try? fm.removeItem(at: tmp) }
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, format.uti, 1, nil) else {
            throw SyncError("This Mac can't write \(format.rawValue.uppercased())")
        }
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw SyncError("Couldn't write \(url.lastPathComponent)") }
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.moveItem(at: tmp, to: url)
        if let d = (try? fm.attributesOfItem(atPath: original.path))?[.creationDate] as? Date {
            try? fm.setAttributes([.creationDate: d, .modificationDate: d], ofItemAtPath: url.path)
        }
    }

    /// Picks a file name that doesn't exist yet: base-ai1.jpg, base-ai2.jpg, …
    static func nextFreeURL(dir: URL, base: String, suffix: String, ext: String) -> URL {
        var n = 1
        while true {
            let u = dir.appendingPathComponent("\(base)-\(suffix)\(n).\(ext)")
            if !FileManager.default.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }
}
