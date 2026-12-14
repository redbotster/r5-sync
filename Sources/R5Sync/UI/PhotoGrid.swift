import AppKit
import SwiftUI

/// The library grid, on NSCollectionView. SwiftUI's LazyVGrid re-hit-tested every realized cell on each scroll
/// frame (≈ 85% of the frame time on a 3,600-photo library on an Intel Mac); a collection view only keeps the
/// visible cells, reuses them, and hit-tests just the one under the pointer. Each cell still renders the SwiftUI
/// `ThumbCell` (in an NSHostingView), but mouse and keyboard handling is AppKit.
struct PhotoGrid: NSViewRepresentable {
    struct Section: Equatable {
        let key: String
        let rels: [String]
    }

    var sections: [Section]
    var thumbSize: CGFloat
    var fill: Bool
    var pinnedHeaders: Bool
    /// Bump to re-render visible cells (selection, flags, new thumbnails) without reloading the data.
    var renderToken: Int
    let controller: GridController
    let cell: (String) -> AnyView
    let header: (Int) -> AnyView
    let menu: (String) -> [GridMenuItem]
    let onClick: (String, Int) -> Void          // rel, clickCount
    let onStackClick: (String) -> Bool          // true if the click hit the cell's stack button
    let onKey: (NSEvent) -> Bool
    let onWillDisplay: (String) -> Void
    var onWidth: (CGFloat) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 4
        layout.minimumLineSpacing = 4
        layout.sectionInset = NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 8)
        let cv = GridCollectionView()
        cv.collectionViewLayout = layout
        cv.isSelectable = false
        cv.backgroundColors = [.clear]
        cv.register(PhotoGridItem.self, forItemWithIdentifier: PhotoGridItem.id)
        cv.register(GridHeaderView.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                    withIdentifier: GridHeaderView.id)
        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator
        cv.coordinator = context.coordinator
        let sv = NSScrollView()
        sv.documentView = cv
        sv.hasVerticalScroller = true
        sv.drawsBackground = false
        sv.automaticallyAdjustsContentInsets = true
        context.coordinator.collectionView = cv
        controller.coordinator = context.coordinator
        context.coordinator.parent = self
        DispatchQueue.main.async { cv.window?.makeFirstResponder(cv) }
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        let c = context.coordinator
        let old = c.parent
        c.parent = self
        controller.coordinator = c
        guard let cv = c.collectionView, let layout = cv.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        layout.sectionHeadersPinToVisibleBounds = pinnedHeaders
        if old == nil || old!.sections != sections {
            c.rebuildIndex()
            cv.reloadData()
        } else {
            if old!.thumbSize != thumbSize || old!.fill != fill || old!.pinnedHeaders != pinnedHeaders { layout.invalidateLayout() }
            if old!.renderToken != renderToken || old!.thumbSize != thumbSize || old!.fill != fill { c.refreshVisible() }
        }
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        var parent: PhotoGrid!
        weak var collectionView: GridCollectionView?
        private(set) var index: [String: IndexPath] = [:]
        private var lastWidth: CGFloat = 0

        func rebuildIndex() {
            var m: [String: IndexPath] = [:]
            for (s, sec) in parent.sections.enumerated() { for (i, r) in sec.rels.enumerated() { m[r] = IndexPath(item: i, section: s) } }
            index = m
        }

        func rel(at ip: IndexPath) -> String? {
            guard ip.section < parent.sections.count, ip.item < parent.sections[ip.section].rels.count else { return nil }
            return parent.sections[ip.section].rels[ip.item]
        }

        func refreshVisible() {
            guard let cv = collectionView else { return }
            for ip in cv.indexPathsForVisibleItems() {
                if let item = cv.item(at: ip) as? PhotoGridItem, let r = rel(at: ip) { item.show(parent.cell(r)) }
            }
            for ip in cv.indexPathsForVisibleSupplementaryElements(ofKind: NSCollectionView.elementKindSectionHeader) {
                if let h = cv.supplementaryView(forElementKind: NSCollectionView.elementKindSectionHeader, at: ip) as? GridHeaderView {
                    h.show(parent.header(ip.section))
                }
            }
        }

        // Data source
        func numberOfSections(in collectionView: NSCollectionView) -> Int { parent.sections.count }
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.sections[section].rels.count
        }
        func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
            let item = cv.makeItem(withIdentifier: PhotoGridItem.id, for: ip) as! PhotoGridItem
            if let r = rel(at: ip) { item.show(parent.cell(r)) }
            return item
        }
        func collectionView(_ cv: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                            at ip: IndexPath) -> NSView {
            let h = cv.makeSupplementaryView(ofKind: kind, withIdentifier: GridHeaderView.id, for: ip) as! GridHeaderView
            h.show(parent.header(ip.section))
            return h
        }

        // Layout: adaptive columns like GridItem(.adaptive(minimum: size, maximum: size * 1.4)).
        func itemSize(width: CGFloat) -> NSSize {
            let s = parent.thumbSize
            let usable = max(1, width - 16)
            let cols = max(1, Int((usable + 4) / (s + 4)))
            let w = min(s * 1.4, (usable - CGFloat(cols - 1) * 4) / CGFloat(cols))
            return NSSize(width: floor(w), height: parent.fill ? s : s * 0.75)
        }
        func collectionView(_ cv: NSCollectionView, layout: NSCollectionViewLayout, sizeForItemAt ip: IndexPath) -> NSSize {
            let w = cv.enclosingScrollView?.contentView.bounds.width ?? cv.bounds.width
            if abs(w - lastWidth) > 0.5 { lastWidth = w; let p = parent; DispatchQueue.main.async { p?.onWidth(w) } }
            return itemSize(width: w)
        }
        func collectionView(_ cv: NSCollectionView, layout: NSCollectionViewLayout, referenceSizeForHeaderInSection section: Int) -> NSSize {
            parent.pinnedHeaders ? NSSize(width: cv.bounds.width, height: 32) : .zero
        }
        func collectionView(_ cv: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt ip: IndexPath) {
            if let r = rel(at: ip) { parent.onWillDisplay(r) }
        }

        // Scrolling
        func scrollTo(_ rel: String, center: Bool) {
            guard let cv = collectionView, let ip = index[rel] else { return }
            cv.scrollToItems(at: [ip], scrollPosition: center ? .centeredVertically : .nearestHorizontalEdge)
        }
        func scrollToSection(_ key: String) {
            guard let cv = collectionView, let s = parent.sections.firstIndex(where: { $0.key == key }),
                  let attrs = cv.collectionViewLayout?.layoutAttributesForSupplementaryView(
                      ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: s))
                    ?? cv.layoutAttributesForItem(at: IndexPath(item: 0, section: s)),
                  let clip = cv.enclosingScrollView?.contentView else { return }
            clip.animator().setBoundsOrigin(NSPoint(x: 0, y: max(0, attrs.frame.minY)))
        }
    }
}

/// Lets LibraryView scroll the AppKit grid (keyboard navigation, scene jumps).
@MainActor
final class GridController {
    fileprivate weak var coordinator: PhotoGrid.Coordinator?
    func scrollTo(_ rel: String, center: Bool = false) { coordinator?.scrollTo(rel, center: center) }
    func scrollToSection(_ key: String) { coordinator?.scrollToSection(key) }
    func focus() { if let cv = coordinator?.collectionView { cv.window?.makeFirstResponder(cv) } }
}

/// A context-menu entry, built by LibraryView and turned into an NSMenu by the grid.
enum GridMenuItem {
    case action(String, enabled: Bool = true, () -> Void)
    case submenu(String, [GridMenuItem])
    case separator

    static func menu(_ items: [GridMenuItem]) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        for it in items {
            switch it {
            case .separator: m.addItem(.separator())
            case let .action(title, enabled, run):
                let mi = NSMenuItem(title: title, action: #selector(MenuAction.fire(_:)), keyEquivalent: "")
                let target = MenuAction(run)
                mi.target = target; mi.representedObject = target; mi.isEnabled = enabled
                m.addItem(mi)
            case let .submenu(title, sub):
                let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                mi.submenu = menu(sub)
                m.addItem(mi)
            }
        }
        return m
    }
}

private final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire(_ sender: Any?) { run() }
}

final class GridCollectionView: NSCollectionView {
    weak var coordinator: PhotoGrid.Coordinator?

    override var acceptsFirstResponder: Bool { true }

    private func rel(for event: NSEvent) -> String? {
        let p = convert(event.locationInWindow, from: nil)
        guard let ip = indexPathForItem(at: p) else { return nil }
        return coordinator?.rel(at: ip)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let c = coordinator, let r = rel(for: event) else { return }
        if event.clickCount == 1, let ip = c.index[r], let item = item(at: ip) {
            let p = item.view.convert(event.locationInWindow, from: nil)     // item view isn't flipped: y=0 is the bottom
            if p.y < 30, p.x > item.view.bounds.width - 70, c.parent.onStackClick(r) { return }   // the burst badge
        }
        c.parent.onClick(r, event.clickCount)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let c = coordinator, let r = rel(for: event) else { return nil }
        if c.index[r] != nil { c.parent.onClick(r, 0) }   // right-click on an unselected photo selects it first
        return GridMenuItem.menu(c.parent.menu(r))
    }

    override func keyDown(with event: NSEvent) {
        if coordinator?.parent.onKey(event) == true { return }
        super.keyDown(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if changed { collectionViewLayout?.invalidateLayout() }
    }
}

/// Cells and headers swallow mouse events so the collection view handles clicks (and AppKit never descends
/// into SwiftUI to hit-test).
final class PassthroughHostingView: NSHostingView<AnyView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    required init(rootView: AnyView) { super.init(rootView: rootView) }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }
}

final class PhotoGridItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("PhotoGridItem")
    private var host: PassthroughHostingView?

    override func loadView() { view = NSView() }

    func show(_ content: AnyView) {
        if let host { host.rootView = content; return }
        let h = PassthroughHostingView(rootView: content)
        h.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(h)
        NSLayoutConstraint.activate([
            h.leadingAnchor.constraint(equalTo: view.leadingAnchor), h.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            h.topAnchor.constraint(equalTo: view.topAnchor), h.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host = h
    }
}

/// Section header. It keeps normal hit-testing so its "Open shoot" link works.
final class GridHeaderView: NSView, NSCollectionViewElement {
    static let id = NSUserInterfaceItemIdentifier("GridHeaderView")
    private var host: NSHostingView<AnyView>?

    func show(_ content: AnyView) {
        if let host { host.rootView = content; return }
        let h = NSHostingView(rootView: content)
        h.translatesAutoresizingMaskIntoConstraints = false
        addSubview(h)
        NSLayoutConstraint.activate([
            h.leadingAnchor.constraint(equalTo: leadingAnchor), h.trailingAnchor.constraint(equalTo: trailingAnchor),
            h.topAnchor.constraint(equalTo: topAnchor), h.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        host = h
    }
}
