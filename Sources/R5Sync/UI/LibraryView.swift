import SwiftUI
import AppKit

// MARK: - Image loading

@MainActor
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()
    init() { cache.countLimit = 1500 }

    func image(_ url: URL, maxPixel: Int? = nil) async -> NSImage? {
        let key = "\(url.path)#\(maxPixel ?? 0)" as NSString
        if let img = cache.object(forKey: key) { return img }
        let cg: CGImage? = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            if let m = maxPixel {
                return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                    kCGImageSourceThumbnailMaxPixelSize: m,
                    kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
            }
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }.value
        guard let cg else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(img, forKey: key)
        return img
    }
}

struct AsyncImageView: View {
    let url: URL
    var maxPixel: Int? = nil
    var contentMode: ContentMode = .fit
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url.path) { image = await ImageCache.shared.image(url, maxPixel: maxPixel) }
    }
}

// MARK: - Library

struct LibraryView: View {
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var nav: Navigator
    @AppStorage("thumbSize", store: SyncEngine.defaults) private var thumbSize: Double = 180
    @AppStorage("thumbFill", store: SyncEngine.defaults) private var thumbFill = true
    @State private var anchor: String?
    @State private var showEdit = false
    @State private var showExport = false
    @State private var confirmAICurate = false
    enum AlbumTarget: Identifiable { case photos, nas; var id: Self { self } }
    @State private var albumTarget: AlbumTarget?
    @State private var albumName = ""
    private var defaultAlbumName: String {
        switch nav.place {
        case .shoot(let d): return "R5 \(d)" + (nav.scope == .all ? "" : " \(nav.scope.title)")
        case .collection(let f): return "R5 \(f.title)"
        case .importer: return "R5"
        }
    }
    @State private var gridWidth: CGFloat = 800
    @FocusState private var gridFocused: Bool

    private var items: [PhotoRecord] {
        _ = library.revision
        return nav.query.isEmpty ? library.records(folder: nav.folder, filter: nav.filter)
                                 : library.search(nav.query, folder: nav.folder, filter: nav.filter)
    }

    private var title: String {
        switch nav.place {
        case .importer: return "Import"
        case .shoot(let d): return Sidebar.dayTitle(d)
        case .collection(let f):
            switch f {
            case .all: return "All Photos"
            case .best: return "Best of Set"
            case .picks: return "Picks"
            case .hidden: return "Hidden"
            case .edited: return "Edited"
            case .videos: return "Videos"
            }
        }
    }

    var body: some View {
        let list = items
        Group {
            if let current = nav.viewer {
                PhotoViewer(rels: list.map(\.rel).contains(current) ? list.map(\.rel) : [current], current: current)
                    .id(nav.place.key)
            } else {
                grid(list)
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle(list))
        .toolbar { toolbar(list) }
        .searchable(text: $nav.query, placement: .toolbar, prompt: "Search captions, tags, notes, names")
        .sheet(isPresented: $showEdit) { AIEditSheet(targets: targetRels(list)) }
        .sheet(isPresented: $showExport) { ExportSheet(targets: targetRels(list)) }
        .sheet(item: $albumTarget) { t in
            let targets = targetRels(list)
            VStack(alignment: .leading, spacing: 12) {
                Text(t == .photos ? "Add \(targets.count) to a Photos album" : "Copy \(targets.count) to a NAS album").font(.title3.bold())
                Text("Edited versions are used where they exist.").foregroundStyle(.secondary)
                TextField("Album name", text: $albumName).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { albumTarget = nil }.keyboardShortcut(.cancelAction)
                    Button(t == .photos ? "Add to Photos" : "Copy to NAS") {
                        let name = albumName
                        albumTarget = nil
                        Task { t == .photos ? await library.addToPhotosAlbum(rels: targets, album: name)
                                            : await library.copyToNASAlbum(rels: targets, album: name) }
                    }.keyboardShortcut(.defaultAction).disabled(albumName.isEmpty)
                }
            }
            .padding(20).frame(width: 420)
        }
        .onReceive(NotificationCenter.default.publisher(for: .r5OpenPhoto)) { n in nav.viewer = n.object as? String }
        .confirmationDialog("Curate with Claude?", isPresented: $confirmAICurate) {
            Button("Run AI curation") { Task { await library.curate(folder: nav.folder, ai: true) } }
        } message: {
            let e = library.aiCurateEstimate(folder: nav.folder)
            Text(String(format: "Claude reviews %d photos: a second opinion on hidden frames, ranking inside each burst, and the best of the set. Estimated cost up to $%.2f.", e.images, e.usd))
        }
    }

    private func subtitle(_ list: [PhotoRecord]) -> String {
        let sel = nav.selection.count
        let base = "\(list.count) \(list.count == 1 ? "item" : "items")"
        return sel > 0 ? "\(sel) selected of \(base)" : base
    }

    /// Selection if any, otherwise everything currently shown.
    private func targetRels(_ list: [PhotoRecord]) -> [String] {
        nav.selection.isEmpty ? list.map(\.rel) : list.map(\.rel).filter(nav.selection.contains)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private func toolbar(_ list: [PhotoRecord]) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { nav.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                .disabled(!nav.canGoBack).help("Back (⌘[ or Esc in the viewer)")
            Button { nav.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                .disabled(!nav.canGoForward).help("Forward (⌘])")
        }
        if case .shoot = nav.place, nav.viewer == nil {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $nav.scope) {
                    Text("All").tag(LibraryFilter.all)
                    Text("Best").tag(LibraryFilter.best)
                    Text("Picks").tag(LibraryFilter.picks)
                    Text("Edited").tag(LibraryFilter.edited)
                    Text("Hidden").tag(LibraryFilter.hidden)
                }
                .pickerStyle(.segmented).fixedSize()
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("Curate on this Mac (free)") { Task { await library.curate(folder: nav.folder, ai: false) } }
                Button("Curate with Claude…") { confirmAICurate = true }.disabled(!ClaudeClient.isConfigured)
                Divider()
                Button("Caption & keyword with Claude") { Task { await library.describe(rels: targetRels(list)) } }
                    .disabled(!ClaudeClient.isConfigured)
                Button("Name scenes with Claude") { Task { await library.nameScenes(folder: nav.folder) } }
                    .disabled(!ClaudeClient.isConfigured)
                Button("Write ratings for Lightroom (XMP)") { Task { await library.writeXMP(folder: nav.folder) } }
                Button("Rebuild thumbnails") { Task { await library.buildThumbnails(rels: nil, force: true) } }
            } label: { Label("Curate", systemImage: "sparkles.rectangle.stack") }
            .disabled(library.busy).help("Hide blurry shots and pick the best")

            Button { showEdit = true } label: { Label("AI Edit", systemImage: "wand.and.stars") }
                .disabled(library.busy || list.isEmpty)
                .help("AI-develop the selection (or everything shown) into new copies")
            Menu {
                Button("Export smaller copies…") { showExport = true }
                Divider()
                Button("Add to Photos album…") { albumTarget = .photos; albumName = defaultAlbumName }
                Button("Copy to NAS album…") { albumTarget = .nas; albumName = defaultAlbumName }
                Divider()
                ShareLink(items: targetRels(list).prefix(200).map { library.shareURL($0) }) {
                    Text("Share (AirDrop, Messages, Mail)…")
                }
            } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .disabled(library.busy || list.isEmpty)
                .help("Export, share, or send the selection (or everything shown) to Photos or the NAS")
            Button { nav.showAssistant.toggle() } label: { Label("Ask Claude", systemImage: "bubble.left.and.text.bubble.right") }
                .help("Tell Claude what to do with your photos (⌘J)")
        }
        if nav.viewer == nil, nav.folder != nil {
            ToolbarItem(placement: .automatic) {
                Menu {
                    ForEach(sectionsFor(list), id: \.key) { sec in
                        Button("\(sec.title)  ·  \(sec.items.count)") { nav.jumpToSection = "section-" + sec.key }
                    }
                } label: { Label("Scenes", systemImage: "list.bullet.below.rectangle") }
                .help("Jump to a scene / routine in this shoot")
            }
        }
        if nav.viewer == nil {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Toggle("Square thumbnails", isOn: $thumbFill)
                    Divider()
                    Button("Larger (+)") { thumbSize = min(480, thumbSize * 1.25) }
                    Button("Smaller (−)") { thumbSize = max(110, thumbSize / 1.25) }
                } label: { Label("View", systemImage: "square.grid.3x3") }
                .help("Thumbnail size and shape")
            }
        }
    }

    // MARK: Grid

    private func columns() -> Int { max(1, Int((gridWidth - 16 + 4) / (thumbSize + 4))) }

    private func grid(_ list: [PhotoRecord]) -> some View {
        let sections = sectionsFor(list)
        let multiDay = sections.count > 1
        return ScrollViewReader { proxy in
            ScrollView {
                if list.isEmpty { emptyState.padding(.top, 80) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: thumbSize, maximum: thumbSize * 1.4), spacing: 4)],
                          spacing: 4, pinnedViews: multiDay ? [.sectionHeaders] : []) {
                    ForEach(sections, id: \.key) { section in
                        let recs = section.items
                        Section {
                            ForEach(recs) { r in
                                ThumbCell(record: r, selected: nav.selection.contains(r.rel), size: thumbSize, fill: thumbFill)
                                    .id(r.rel)
                                    .onTapGesture(count: 2) { nav.open(r.rel) }
                                    .onTapGesture { click(r.rel, in: list) }
                                    .contextMenu { contextMenu(r) }
                            }
                        } header: {
                            if multiDay {
                                HStack(spacing: 8) {
                                    Text(section.title).font(.headline)
                                    if let sub = section.subtitle { Text(sub).foregroundStyle(.secondary) }
                                    Text("\(recs.count)").foregroundStyle(.secondary)
                                    Spacer()
                                    if nav.folder == nil { Button("Open shoot") { nav.place = .shoot(section.key) }.buttonStyle(.link) }
                                }
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .frame(maxWidth: .infinity)
                                .background(.bar)
                                .id("section-" + section.key)
                            }
                        }
                    }
                }
                .padding(8)
            }
            .background(GeometryReader { g in Color.clear.onAppear { gridWidth = g.size.width }
                .onChange(of: g.size.width) { gridWidth = g.size.width } })
            .focusable()
            .focused($gridFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                let flat = sections.flatMap { $0.items }.map(\.rel)
                guard !flat.isEmpty else { return .ignored }
                let cur = anchor.flatMap { flat.firstIndex(of: $0) } ?? -1
                let step: Int
                switch press.key {
                case .leftArrow: step = -1
                case .rightArrow: step = 1
                case .upArrow: step = -columns()
                default: step = columns()
                }
                let next = cur < 0 ? 0 : min(max(cur + step, 0), flat.count - 1)
                let rel = flat[next]
                if press.modifiers.contains(.shift), let a = anchor, let ai = flat.firstIndex(of: a) {
                    nav.selection.formUnion(flat[min(ai, next)...max(ai, next)])
                } else {
                    nav.selection = [rel]
                }
                anchor = rel
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(rel) }
                return .handled
            }
            .onChange(of: nav.jumpToSection) {
                if let j = nav.jumpToSection { withAnimation { proxy.scrollTo(j, anchor: .top) }; nav.jumpToSection = nil }
            }
            .onKeyPress(.return) { if let a = anchor ?? nav.selection.first { nav.open(a) }; return .handled }
            .onKeyPress(characters: .init(charactersIn: "+=-")) { press in
                thumbSize = press.characters == "-" ? max(110, thumbSize / 1.25) : min(480, thumbSize * 1.25)
                return .handled
            }
            .onKeyPress(characters: .init(charactersIn: "pxu ")) { press in
                let targets = Array(nav.selection)
                switch press.characters {
                case "p": library.setFlag(.pick, for: targets)
                case "x": library.setFlag(.hidden, for: targets)
                case "u": library.setFlag(.none, for: targets)
                case " ": if let first = anchor ?? nav.selection.first { nav.open(first) }
                default: return .ignored
                }
                return .handled
            }
            .onKeyPress(.escape) { nav.selection = []; return .handled }
            .onAppear {
                gridFocused = true
                if let a = nav.selection.first { anchor = a; proxy.scrollTo(a, anchor: .center) }
            }
        }
    }

    struct GridSection { let key: String; let title: String; let subtitle: String?; let items: [PhotoRecord] }

    /// Days when browsing across shoots; scenes (routines/sets) inside a shoot.
    private func sectionsFor(_ list: [PhotoRecord]) -> [GridSection] {
        if nav.folder == nil {
            return Dictionary(grouping: list, by: \.folder).sorted { $0.key > $1.key }
                .map { GridSection(key: $0.key, title: Sidebar.dayTitle($0.key), subtitle: nil, items: $0.value) }
        }
        let names = library.sceneNames
        let tf = DateFormatter(); tf.timeStyle = .short
        return Dictionary(grouping: list, by: { $0.scene ?? 0 }).sorted { $0.key < $1.key }.map { sc, items in
            let key = "\(nav.folder ?? "")#\(sc)"
            let time = items.compactMap(\.captureDate).min().map { tf.string(from: $0) }
            return GridSection(key: "\(sc)", title: names[key] ?? (sc == 0 ? "Photos" : "Scene \(sc)"),
                               subtitle: [names[key] != nil ? "Scene \(sc)" : nil, time].compactMap { $0 }.joined(separator: " · "),
                               items: items)
        }
    }

    @ViewBuilder private var emptyState: some View {
        switch nav.filter {
        case .hidden: ContentUnavailableView("Nothing hidden", systemImage: "eye.slash", description: Text("Blurry and unusable frames land here after curation."))
        case .best, .picks: ContentUnavailableView("No picks yet", systemImage: "star",
            description: Text("Run Curate (toolbar) or press P on photos you like."))
        case .edited: ContentUnavailableView("No edits yet", systemImage: "wand.and.stars", description: Text("Select photos and press AI Edit."))
        default:
            if !nav.query.isEmpty {
                ContentUnavailableView.search(text: nav.query)
            } else {
                ContentUnavailableView("No photos", systemImage: "photo",
                    description: Text(library.catalog.records.isEmpty ? "Import from a camera or card first (⌘1)." : "Nothing here yet."))
            }
        }
    }

    private func click(_ rel: String, in list: [PhotoRecord]) {
        gridFocused = true
        let mods = NSEvent.modifierFlags
        if mods.contains(.command) {
            if nav.selection.contains(rel) { nav.selection.remove(rel) } else { nav.selection.insert(rel) }
            anchor = rel
        } else if mods.contains(.shift), let a = anchor,
                  let i = list.firstIndex(where: { $0.rel == a }), let j = list.firstIndex(where: { $0.rel == rel }) {
            nav.selection = Set(list[min(i, j)...max(i, j)].map(\.rel))
        } else {
            nav.selection = [rel]; anchor = rel
        }
    }

    @ViewBuilder
    private func contextMenu(_ r: PhotoRecord) -> some View {
        let targets = nav.selection.contains(r.rel) ? Array(nav.selection) : [r.rel]
        Button("Open") { nav.open(r.rel) }
        if nav.folder == nil { Button("Go to Shoot") { nav.place = .shoot(r.folder); nav.selection = [r.rel] } }
        Divider()
        Button("Pick (P)") { library.setFlag(.pick, for: targets) }
        Button("Hide (X)") { library.setFlag(.hidden, for: targets) }
        Button("Clear flag (U)") { library.setFlag(.none, for: targets) }
        Divider()
        Button("AI Edit…") { nav.selection = Set(targets); showEdit = true }
        Button("Export…") { nav.selection = Set(targets); showExport = true }
        Divider()
        Button("Show original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([library.originalURL(r.rel)]) }
    }
}

struct ThumbCell: View {
    @EnvironmentObject var library: LibraryEngine
    let record: PhotoRecord
    let selected: Bool
    let size: Double
    var fill = true

    var body: some View {
        Color.black.opacity(0.25)
            .frame(maxWidth: .infinity)
            .frame(height: fill ? size : size * 0.75)
            .overlay {
                AsyncImageView(url: library.thumbURL(record.rel), contentMode: fill ? .fill : .fit)
                    .opacity(record.isHidden ? 0.4 : 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(alignment: .top) {
                HStack(spacing: 3) {
                    if record.isBest { badge("crown.fill", .yellow, "Best of set") }
                    else if record.isPick { badge(record.flag == .pick ? "star.fill" : "star", .yellow,
                                                  record.flag == .pick ? "Your pick" : "Auto pick") }
                    if record.isHidden { badge("eye.slash.fill", record.flag == .hidden ? .red : .orange,
                                               record.flag == .hidden ? "Hidden by you" : (record.auto?.label ?? "Hidden")) }
                    if !record.edits.isEmpty { badge("wand.and.stars", .purple, "Edited") }
                    Spacer(minLength: 0)
                    if record.isVideo { badge("play.fill", .white, "Video") }
                }
                .padding(5)
            }
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(selected ? Color.accentColor : .clear, lineWidth: 3).padding(-2))
            .contentShape(Rectangle())
            .help(tooltip)
    }

    private var tooltip: String {
        var t = [record.name]
        if let a = record.auto { t.append(a.label) }
        if let s = record.score { t.append("Score \(Int(s))") }
        if let n = record.ai?.note, !n.isEmpty { t.append("Claude: \(n)") }
        if let c = record.caption { t.append(c) }
        return t.joined(separator: "\n")
    }

    private func badge(_ symbol: String, _ color: Color, _ help: String) -> some View {
        Image(systemName: symbol).font(.caption2.weight(.bold)).foregroundStyle(color)
            .padding(4).background(.black.opacity(0.6), in: Circle())
            .help(help)
    }
}
