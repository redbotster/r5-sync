import SwiftUI
import AppKit
import ImageIO

/// Drives a `ZoomableImage` from buttons and keyboard shortcuts.
@MainActor
final class ZoomState: ObservableObject {
    /// Current magnification as a percentage of the image's real pixels (100 = 1 image pixel per screen pixel).
    @Published fileprivate(set) var percent: Int = 0
    @Published fileprivate(set) var isFit = true
    fileprivate weak var scroll: ZoomScrollView?

    func zoomIn() { scroll?.zoom(by: 1.5) }
    func zoomOut() { scroll?.zoom(by: 1 / 1.5) }
    func fit() { scroll?.fitToWindow(animated: true) }
    func actualPixels() { scroll?.zoomToActual(at: nil) }
    func toggle() { isFit ? actualPixels() : fit() }
}

/// An image you can zoom with trackpad pinch, ⌘/⌥ + scroll wheel, double-click, buttons or keys.
/// Shows a fast preview first and swaps in the full-resolution image as soon as you zoom past "fit".
struct ZoomableImage: NSViewRepresentable {
    let previewURL: URL
    /// Full-resolution source (the original or an edited copy). For RAW files the camera's full-size embedded JPEG is used.
    let fullURL: URL
    @ObservedObject var state: ZoomState

    func makeNSView(context: Context) -> ZoomScrollView {
        let v = ZoomScrollView()
        v.onChange = { [weak state] pct, fit in
            Task { @MainActor in state?.percent = pct; state?.isFit = fit }
        }
        state.scroll = v
        v.load(preview: previewURL, full: fullURL)
        return v
    }

    func updateNSView(_ v: ZoomScrollView, context: Context) {
        state.scroll = v
        if v.fullURL != fullURL || v.previewURL != previewURL { v.load(preview: previewURL, full: fullURL) }
    }
}

/// Keeps the image centered when it's smaller than the window.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let doc = documentView else { return r }
        if r.width > doc.frame.width { r.origin.x = (doc.frame.width - r.width) / 2 }
        if r.height > doc.frame.height { r.origin.y = (doc.frame.height - r.height) / 2 }
        return r
    }
}

private final class ZoomImageView: NSImageView {
    var onDoubleClick: ((NSPoint) -> Void)?
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?(convert(event.locationInWindow, from: nil)) }
        else { super.mouseDown(with: event) }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override var mouseDownCanMoveWindow: Bool { false }
    // Drag to pan.
    override func mouseDragged(with event: NSEvent) {
        guard let clip = enclosingScrollView?.contentView else { return }
        var o = clip.bounds.origin
        o.x -= event.deltaX / (enclosingScrollView?.magnification ?? 1)
        o.y += event.deltaY / (enclosingScrollView?.magnification ?? 1)
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: o, size: clip.bounds.size)).origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }
}

final class ZoomScrollView: NSScrollView {
    private let imageView = ZoomImageView()
    private(set) var previewURL: URL?
    private(set) var fullURL: URL?
    private var pixelSize = CGSize(width: 1, height: 1)
    private var loadedFull = false
    private var loadToken = UUID()
    /// Until the user zooms, the image keeps fitting the window (also across window resizes and late layout).
    private var userZoomed = false
    private var loadedAt = Date()
    var onChange: ((Int, Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentView = CenteringClipView()
        documentView = imageView
        imageView.imageScaling = .scaleAxesIndependently
        imageView.onDoubleClick = { [weak self] p in
            // The double-click that opened the viewer from the grid must not also zoom it.
            guard let self, Date().timeIntervalSince(self.loadedAt) > 0.7 else { return }
            if self.magnification > self.fitMagnification * 1.05 { self.fitToWindow(animated: true) } else { self.zoomToActual(at: p) }
        }
        allowsMagnification = true
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        drawsBackground = true
        backgroundColor = .black
        minMagnification = 0.01
        maxMagnification = 16
        NotificationCenter.default.addObserver(self, selector: #selector(didMagnify), name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var scaleFactor: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    /// Document size in points such that magnification 1.0 = one image pixel per screen pixel.
    private var docSize: CGSize { CGSize(width: pixelSize.width / scaleFactor, height: pixelSize.height / scaleFactor) }
    var fitMagnification: CGFloat {
        let b = bounds.size
        guard docSize.width > 0, docSize.height > 0, b.width > 0 else { return 1 }
        return min(b.width / docSize.width, b.height / docSize.height)
    }

    func load(preview: URL, full: URL) {
        previewURL = preview; fullURL = full; loadedFull = false; userZoomed = false; loadedAt = Date()
        let token = UUID(); loadToken = token
        imageView.image = nil
        Task.detached(priority: .userInitiated) {
            let dims = Self.pixelDimensions(full) ?? Self.pixelDimensions(preview)
            let cg = Self.decode(preview, maxPixel: 2400)
            await MainActor.run {
                guard self.loadToken == token else { return }
                if let cg { self.imageView.image = NSImage(cgImage: cg, size: .zero) }
                if let dims { self.pixelSize = dims } else if let cg { self.pixelSize = CGSize(width: cg.width, height: cg.height) }
                self.imageView.frame = NSRect(origin: .zero, size: self.docSize)
                self.fitToWindow(animated: false)
            }
        }
    }

    override func layout() {
        super.layout()
        minMagnification = min(fitMagnification, 1) * 0.5
        if !userZoomed { magnification = fitMagnification }
        report()
    }

    func fitToWindow(animated: Bool) {
        userZoomed = false
        let m = fitMagnification
        if animated { animator().magnification = m } else { magnification = m }
        report()
    }

    func zoomToActual(at docPoint: NSPoint?) {
        let p = docPoint ?? NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        userZoomed = true
        setMagnification(1, centeredAt: p)
        loadFullIfNeeded(); report()
    }

    func zoom(by factor: CGFloat, at docPoint: NSPoint? = nil) {
        let p = docPoint ?? NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        let m = min(maxMagnification, max(minMagnification, magnification * factor))
        userZoomed = m > fitMagnification * 1.01
        setMagnification(m, centeredAt: p)
        loadFullIfNeeded(); report()
    }

    /// ⌘ or ⌥ + scroll wheel zooms around the pointer; plain scrolling pans.
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            let p = imageView.convert(event.locationInWindow, from: nil)
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 100 : event.scrollingDeltaY / 10
            zoom(by: exp(dy), at: p)
        } else {
            super.scrollWheel(with: event)
        }
    }

    @objc private func didMagnify() {
        userZoomed = magnification > fitMagnification * 1.01
        if !userZoomed { magnification = fitMagnification }
        loadFullIfNeeded(); report()
    }

    private func report() {
        let fit = magnification <= fitMagnification * 1.01
        onChange?(Int((magnification * 100).rounded()), fit)
    }

    private func loadFullIfNeeded() {
        guard !loadedFull, magnification > fitMagnification * 1.1, let full = fullURL else { return }
        loadedFull = true
        let token = loadToken
        Task.detached(priority: .userInitiated) {
            guard let cg = Self.decode(full, maxPixel: nil) else { return }
            await MainActor.run {
                guard self.loadToken == token else { return }
                self.imageView.image = NSImage(cgImage: cg, size: .zero)
            }
        }
    }

    nonisolated static func pixelDimensions(_ url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let o = p[kCGImagePropertyOrientation] as? Int ?? 1
        return o >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// Decodes with orientation applied. For RAW this returns the full-size embedded JPEG (no RAW decode).
    nonisolated static func decode(_ url: URL, maxPixel: Int?) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var o: [CFString: Any] = [kCGImageSourceCreateThumbnailWithTransform: true,
                                  kCGImageSourceCreateThumbnailFromImageIfAbsent: true]
        o[kCGImageSourceThumbnailMaxPixelSize] = maxPixel ?? 20000
        return CGImageSourceCreateThumbnailAtIndex(src, 0, o as CFDictionary)
    }
}

/// Zoom buttons for the viewer's corner.
struct ZoomControls: View {
    @ObservedObject var state: ZoomState
    var body: some View {
        HStack(spacing: 2) {
            Button { state.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }.help("Zoom out (−)")
            Text("\(state.percent)%").font(.caption.monospacedDigit()).frame(width: 46)
            Button { state.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }.help("Zoom in (+)")
            Divider().frame(height: 16)
            Button("Fit") { state.fit() }.help("Fit to window (0)").fontWeight(state.isFit ? .bold : .regular)
            Button("1:1") { state.actualPixels() }.help("Actual pixels (1) — or double-click the photo")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(12)
    }
}
