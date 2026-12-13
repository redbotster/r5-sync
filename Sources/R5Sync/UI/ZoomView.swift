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

/// Keeps several zoomable images at the same relative zoom and position (compare view, before/after split).
@MainActor
final class ZoomLink {
    private final class Weak { weak var v: ZoomScrollView?; init(_ v: ZoomScrollView) { self.v = v } }
    private var views: [Weak] = []
    private var syncing = false

    func register(_ v: ZoomScrollView) {
        views.removeAll { $0.v == nil }
        if !views.contains(where: { $0.v === v }) { views.append(Weak(v)) }
    }

    func changed(_ source: ZoomScrollView) {
        guard !syncing, let state = source.relativeState else { return }
        syncing = true
        for w in views { if let v = w.v, v !== source { v.apply(relative: state) } }
        syncing = false
    }

    func fitOthers(_ source: ZoomScrollView) {
        guard !syncing else { return }
        syncing = true
        for w in views { if let v = w.v, v !== source { v.fitToWindow(animated: true) } }
        syncing = false
    }
}

/// An image you can zoom with trackpad pinch, ⌘/⌥ + scroll wheel, double-click, buttons or keys.
/// Shows a fast preview first and swaps in the full-resolution image as soon as you zoom past "fit".
struct ZoomableImage: NSViewRepresentable {
    let previewURL: URL
    /// Full-resolution source (the original or an edited copy). For RAW files the camera's full-size embedded JPEG is used.
    let fullURL: URL
    @ObservedObject var state: ZoomState
    var link: ZoomLink? = nil

    func makeNSView(context: Context) -> ZoomScrollView {
        let v = ZoomScrollView()
        v.link = link; link?.register(v)
        v.onChange = { [weak state] pct, fit in
            Task { @MainActor in state?.percent = pct; state?.isFit = fit }
        }
        state.scroll = v
        v.load(preview: previewURL, full: fullURL)
        return v
    }

    func updateNSView(_ v: ZoomScrollView, context: Context) {
        state.scroll = v
        v.link = link; link?.register(v)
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
    private var sized = false              // real pixel size known (image metadata loaded)
    var onChange: ((Int, Bool) -> Void)?
    weak var link: ZoomLink?

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentView = CenteringClipView()
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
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
        // Zoomed in when you step to the next photo? Stay at the same zoom and spot (checking focus across a burst).
        let carry = (userZoomed && sized) ? relativeState : nil
        previewURL = preview; fullURL = full; loadedFull = false; userZoomed = false; loadedAt = Date(); sized = false
        let token = UUID(); loadToken = token
        // Prefetched by the viewer: show it this frame, no flash of black.
        if let cached = PreviewCache.shared.get(preview) {
            imageView.image = NSImage(cgImage: cached, size: .zero)
            pixelSize = CGSize(width: cached.width, height: cached.height); sized = true
            imageView.frame = NSRect(origin: .zero, size: docSize)
            fitToWindow(animated: false)
        } else {
            imageView.image = nil
        }
        Task.detached(priority: .userInitiated) {
            let dims = Self.pixelDimensions(full) ?? Self.pixelDimensions(preview)
            let cg = PreviewCache.shared.load(preview)
            await MainActor.run {
                guard self.loadToken == token else { return }
                if let cg { self.imageView.image = NSImage(cgImage: cg, size: .zero) }
                if let dims { self.pixelSize = dims } else if let cg { self.pixelSize = CGSize(width: cg.width, height: cg.height) }
                self.sized = true
                self.imageView.frame = NSRect(origin: .zero, size: self.docSize)
                self.fitToWindow(animated: false)
                if let carry { self.apply(relative: carry) }
            }
        }
    }

    override func layout() {
        super.layout()
        updateMinimum()
        if !userZoomed { magnification = fitMagnification }
        report()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateMinimum()
        if !userZoomed { magnification = fitMagnification; report() }
    }

    /// "Fit" must never be clamped by a minimum computed before the view had its real size.
    private func updateMinimum() { minMagnification = min(fitMagnification, 1) * 0.5 }

    func fitToWindow(animated: Bool) {
        let wasZoomed = userZoomed
        userZoomed = false
        updateMinimum()
        let m = fitMagnification
        if animated { animator().magnification = m } else { magnification = m }
        report()
        if wasZoomed { link?.fitOthers(self) }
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

    /// Only the image the user is actually zooming or panning drives the others.
    @objc private func boundsChanged() { if userZoomed { link?.changed(self) } }

    /// Zoom relative to "fit" and the visible center as a fraction of the image.
    struct RelativeState { let zoom: CGFloat; let center: CGPoint }
    var relativeState: RelativeState? {
        let d = docSize
        guard sized, d.width > 0, d.height > 0, fitMagnification > 0 else { return nil }
        let b = contentView.bounds
        return RelativeState(zoom: magnification / fitMagnification, center: CGPoint(x: b.midX / d.width, y: b.midY / d.height))
    }

    func apply(relative s: RelativeState) {
        let d = docSize
        guard sized, d.width > 0 else { return }
        userZoomed = s.zoom > 1.01
        let m = userZoomed ? fitMagnification * s.zoom : fitMagnification
        setMagnification(m, centeredAt: NSPoint(x: s.center.x * d.width, y: s.center.y * d.height))
        loadFullIfNeeded(); report()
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
        if let cg = FullImageCache.shared.get(full) { imageView.image = NSImage(cgImage: cg, size: .zero); return }
        let token = loadToken
        Task.detached(priority: .userInitiated) {
            guard let cg = FullImageCache.shared.load(full) else { return }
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
    nonisolated static func decode(_ url: URL, maxPixel: Int?) -> CGImage? { ImageDecode.decode(url, maxPixel: maxPixel) }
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
            Button("Fit") { state.fit() }.help("Fit to window (Z toggles)").fontWeight(state.isFit ? .bold : .regular)
            Button("1:1") { state.actualPixels() }.help("Actual pixels (Z) — or double-click the photo")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(12)
    }
}


/// Full-resolution images (≈180 MB each decoded for 45 MP) for 100% zoom: the last few stay in memory,
/// and the viewer decodes the next photo ahead while you're zoomed in.
final class FullImageCache: @unchecked Sendable {
    static let shared = FullImageCache()
    private let cache = NSCache<NSURL, CGImage>()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var pending: Set<URL> = []
    init() {
        let ram = Int(ProcessInfo.processInfo.physicalMemory)
        cache.totalCostLimit = max(400 << 20, min(1200 << 20, ram / 8))
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
    }

    func get(_ url: URL) -> CGImage? { cache.object(forKey: url as NSURL) }

    func load(_ url: URL) -> CGImage? {
        if let c = get(url) { return c }
        guard let cg = ImageDecode.decode(url, maxPixel: nil) else { return nil }
        cache.setObject(cg, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        return cg
    }

    func prefetch(_ urls: [URL]) {
        for u in urls where get(u) == nil {
            lock.lock(); let fresh = pending.insert(u).inserted; lock.unlock()
            guard fresh else { continue }
            queue.addOperation { [self] in
                _ = load(u)
                lock.lock(); pending.remove(u); lock.unlock()
            }
        }
    }
}
