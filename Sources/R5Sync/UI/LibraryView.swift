import SwiftUI
import AppKit

// MARK: - Image loading

@MainActor
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()
    private var inflight: [NSString: Task<NSImage?, Never>] = [:]
    init() { cache.countLimit = 3000; cache.totalCostLimit = 600 << 20 }

    func cached(_ url: URL, maxPixel: Int? = nil) -> NSImage? { cache.object(forKey: Self.key(url, maxPixel)) }

    func image(_ url: URL, maxPixel: Int? = nil) async -> NSImage? {
        let key = Self.key(url, maxPixel)
        if let img = cache.object(forKey: key) { return img }
        if let t = inflight[key] { return await t.value }
        let t = Task<NSImage?, Never> {
            let cg = await Task.detached(priority: .userInitiated) { ImageDecode.decode(url, maxPixel: maxPixel) }.value
            guard let cg else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        inflight[key] = t
        let img = await t.value
        inflight[key] = nil
        if let img, let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cache.setObject(img, forKey: key, cost: cg.bytesPerRow * cg.height)
        }
        return img
    }

    /// Warms the cache (e.g. the rows just past the visible ones).
    func prefetch(_ urls: [URL], maxPixel: Int? = nil) {
        for u in urls where cache.object(forKey: Self.key(u, maxPixel)) == nil {
            Task(priority: .utility) { _ = await image(u, maxPixel: maxPixel) }
        }
    }

    private static func key(_ url: URL, _ maxPixel: Int?) -> NSString { "\(url.path)#\(maxPixel ?? 0)" as NSString }
}

/// Decoding that finishes off the main thread (ImageIO otherwise decodes lazily, at first draw, on main).
enum ImageDecode {
    nonisolated static func decode(_ url: URL, maxPixel: Int?) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var o: [CFString: Any] = [kCGImageSourceCreateThumbnailWithTransform: true,
                                  kCGImageSourceCreateThumbnailFromImageAlways: false,
                                  kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                                  kCGImageSourceShouldCacheImmediately: true]
        if let m = maxPixel { o[kCGImageSourceThumbnailMaxPixelSize] = m }
        else {
            // Full size: the thumbnail API with a huge limit returns the image itself, decoded now.
            o[kCGImageSourceThumbnailMaxPixelSize] = 20000
        }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, o as CFDictionary)
    }
}

/// Fit-size viewer previews, shared by the viewer, compare view and neighbour prefetching (thread-safe).
final class PreviewCache: @unchecked Sendable {
    static let shared = PreviewCache()
    private let cache = NSCache<NSURL, CGImage>()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var pending: Set<URL> = []
    static let maxPixel = 2400
    init() { cache.totalCostLimit = 900 << 20; queue.maxConcurrentOperationCount = 2; queue.qualityOfService = .userInitiated }

    func get(_ url: URL) -> CGImage? { cache.object(forKey: url as NSURL) }

    /// Decodes now (call off the main thread), caching the result.
    func load(_ url: URL) -> CGImage? {
        if let c = get(url) { return c }
        guard let cg = ImageDecode.decode(url, maxPixel: Self.maxPixel) else { return nil }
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

struct AsyncImageView: View {
    let url: URL
    var maxPixel: Int? = nil
    var contentMode: ContentMode = .fit
    /// Changes when new thumbnails may exist (library revision); a missing image retries then.
    var reloadKey = 0
    @State private var image: NSImage?

    var body: some View {
        let shown = image ?? ImageCache.shared.cached(url, maxPixel: maxPixel)
        ZStack {
            if let image = shown {
                Image(nsImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: "\(url.path)|\(image == nil ? reloadKey : 0)") {
            if let c = ImageCache.shared.cached(url, maxPixel: maxPixel) { image = c; return }
            image = nil
            image = await ImageCache.shared.image(url, maxPixel: maxPixel)
        }
    }
}

// MARK: - Library

struct LibraryView: View {
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var nav: Navigator
    @AppStorage("thumbSize", store: SyncEngine.defaults) private var thumbSize: Double = 180
    @AppStorage("thumbFill", store: SyncEngine.defaults) private var thumbFill = true
    @AppStorage("stackBursts", store: SyncEngine.defaults) private var stackBursts = false
    @State private var expanded: Set<String> = []     // "folder#group" stacks the user opened
    @State private var anchor: String?
    @State private var showEdit = false
    @State private var showEnhance = false
    @State private var aiCurateEstimate: (images: Int, usd: Double) = (0, 0)
    @State private var showExport = false
    @State private var confirmAICurate = false
    enum AlbumTarget: Identifiable { case photos, nas, google; var id: Self { self } }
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
    @State private var gridController = GridController()
    @FocusState private var gridFocused: Bool

    private var allItems: [PhotoRecord] {
        _ = library.revision
        let key = "grid|\(nav.folder ?? "*")|\(nav.filter.rawValue)|\(nav.query)|\(library.personMatches?.rels.count ?? -1)|\(library.personMatches?.rels.first ?? "")"
        return library.memoized(key) { computeAllItems() }
    }

    private func computeAllItems() -> [PhotoRecord] {
        if let m = library.personMatches {
            let by = Dictionary(library.records(folder: nil, filter: .all).map { ($0.rel, $0) }, uniquingKeysWith: { a, _ in a })
            return m.rels.compactMap { by[$0] }
        }
        return nav.query.isEmpty ? library.records(folder: nav.folder, filter: nav.filter)
                                 : library.search(nav.query, folder: nav.folder, filter: nav.filter)
    }

    private static func stackKey(_ r: PhotoRecord) -> String? { r.groupID.map { "\(r.folder)#\($0)" } }

    /// Burst / similar-shot groups present in the list, with their sizes.
    private var stackSizeMap: [String: Int] {
        let all = allItems
        return library.memoized("stacks|\(nav.folder ?? "*")|\(nav.filter.rawValue)|\(nav.query)|\(all.count)") { stackSizes(all) }
    }

    private func stackSizes(_ all: [PhotoRecord]) -> [String: Int] {
        var n: [String: Int] = [:]
        for r in all { if let k = Self.stackKey(r) { n[k, default: 0] += 1 } }
        return n
    }

    /// With "Stack bursts" on, each group shows only its best frame (unless expanded).
    private var items: [PhotoRecord] {
        let all = allItems
        guard stackBursts else { return all }
        let key = "stacked|\(nav.folder ?? "*")|\(nav.filter.rawValue)|\(nav.query)|\(all.count)|\(expanded.sorted().joined(separator: ","))"
        return library.memoized(key) { stacked(all) }
    }

    private func stacked(_ all: [PhotoRecord]) -> [PhotoRecord] {
        var bestOf: [String: PhotoRecord] = [:]
        for r in all {
            guard let k = Self.stackKey(r), !expanded.contains(k) else { continue }
            if let b = bestOf[k] {
                func rank(_ x: PhotoRecord) -> (Int, Double) {
                    (x.flag == .pick ? 3 : x.isBest ? 2 : x.isPick ? 1 : 0, x.score ?? 0)
                }
                if rank(r) > rank(b) { bestOf[k] = r }
            } else { bestOf[k] = r }
        }
        return all.filter { r in
            guard let k = Self.stackKey(r), !expanded.contains(k) else { return true }
            return bestOf[k]?.rel == r.rel
        }
    }

    private func toggleStack(_ r: PhotoRecord) {
        guard let k = Self.stackKey(r) else { return }
        if expanded.contains(k) { expanded.remove(k) } else { expanded.insert(k) }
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
            if let c = nav.compare, c.count >= 2 {
                CompareView(rels: c).id(c.joined())
            } else if let current = nav.viewer {
                let rels = nav.reviewList ?? list.map(\.rel)
                PhotoViewer(rels: rels.contains(current) ? rels : [current], current: current)
                    .id(nav.place.key + (nav.reviewList == nil ? "" : "#review"))
            } else {
                VStack(spacing: 0) { personBanner; pendingBanner; elsewhereBanner; grid(list) }
            }
        }
        .onChange(of: nav.place) { _, _ in library.personMatches = nil }
        .navigationTitle(title)
        .navigationSubtitle(subtitle(list))
        .toolbar { toolbar(list) }
        .searchable(text: $nav.query, placement: .toolbar, prompt: "Search captions, tags, notes, names")
        .sheet(isPresented: $showEdit) { AIEditSheet(targets: targetRels(list)) }
        .sheet(isPresented: $showEnhance) { EnhanceSheet(targets: targetRels(list)) }
        .sheet(isPresented: $showExport) { ExportSheet(targets: targetRels(list)) }
        .sheet(item: $looksFor) { t in LooksSheet(rel: t.rel) }
        .sheet(isPresented: $showGallery) { GallerySheet(targets: targetRels(list), defaultTitle: defaultAlbumName.replacingOccurrences(of: "R5 ", with: "")) }
        .task(id: nav.query) { await countElsewhere() }
        .sheet(item: $albumTarget) { t in
            let targets = targetRels(list)
            VStack(alignment: .leading, spacing: 12) {
                Text(t == .photos ? "Add \(targets.count) to a Photos album" : t == .nas ? "Copy \(targets.count) to a NAS album"
                     : "Upload \(targets.count) to Google Photos").font(.title3.bold())
                Text("Edited versions are used where they exist." + (t == .google ? " RAW originals are sent as full-size JPEGs. Uploads count toward your Google storage." : ""))
                    .foregroundStyle(.secondary)
                if t == .google && !GooglePhotos.shared.signedIn {
                    Label("Sign in to Google Photos first: Settings (⌘,) → Sharing", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                TextField("Album name", text: $albumName).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { albumTarget = nil }.keyboardShortcut(.cancelAction)
                    Button(t == .photos ? "Add to Photos" : t == .nas ? "Copy to NAS" : "Upload") {
                        let name = albumName
                        albumTarget = nil
                        Task {
                            switch t {
                            case .photos: await library.addToPhotosAlbum(rels: targets, album: name)
                            case .nas: await library.copyToNASAlbum(rels: targets, album: name)
                            case .google: await library.uploadToGooglePhotos(rels: targets, album: name)
                            }
                        }
                    }.keyboardShortcut(.defaultAction).disabled(albumName.isEmpty || (t == .google && !GooglePhotos.shared.signedIn))
                }
            }
            .padding(20).frame(width: 420)
        }
        .onReceive(NotificationCenter.default.publisher(for: .r5OpenPhoto)) { n in
            if let c = n.object as? [String] { nav.compare = c.isEmpty ? nil : c; return }
            nav.compare = nil
            nav.viewer = n.object as? String
        }
        .confirmationDialog("Curate with Claude?", isPresented: $confirmAICurate) {
            Button("Run AI curation") { Task { await library.curate(folder: nav.folder, ai: true) } }
        } message: {
            let e = aiCurateEstimate
            Text(String(format: "Claude reviews %d photos: a second opinion on hidden frames, ranking inside each burst, and the best of the set. Estimated cost up to $%.2f.", e.images, e.usd))
        }
    }

    @State private var personName = ""
    @State private var naming = false
    struct LooksTarget: Identifiable { let rel: String; var id: String { rel } }
    @State private var looksFor: LooksTarget?
    @State private var showGallery = false
    @State private var elsewhere = 0

    /// How many matches the search has in the other library (NAS ⇄ Mac), from its saved catalog.
    private func countElsewhere() async {
        let q = nav.query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2, let other = otherRoot else { elsewhere = 0; return }
        try? await Task.sleep(nanoseconds: 350_000_000)          // debounce typing
        guard q == nav.query.trimmingCharacters(in: .whitespaces) else { return }
        elsewhere = await Task.detached { LibrarySearch(catalog: Catalog(root: other)).search(q).count }.value
    }
    private var otherRoot: URL? {
        let local = engine.destination.standardizedFileURL
        if library.root.standardizedFileURL != local { return local }
        return engine.nasTarget.flatMap { t in t.mountedRoot().map { t.subpath.isEmpty ? $0 : $0.appendingPathComponent(t.subpath) } }
    }

    @ViewBuilder private var elsewhereBanner: some View {
        if elsewhere > 0, !nav.query.isEmpty, let other = otherRoot {
            let onNAS = library.root.standardizedFileURL != engine.destination.standardizedFileURL
            HStack {
                Image(systemName: "magnifyingglass")
                Text("\(elsewhere) more match\(elsewhere == 1 ? "" : "es") \(onNAS ? "in the library on this Mac" : "on the NAS (older shoots)")")
                Spacer()
                Button(onNAS ? "Search this Mac" : "Search the NAS") {
                    let q = nav.query
                    library.setRoot(other); nav.place = .collection(.all); nav.query = q
                }.controlSize(.small)
            }
            .font(.callout).padding(.horizontal, 12).padding(.vertical, 8).background(.bar)
        }
    }

    @ViewBuilder private var pendingBanner: some View {
        if let p = library.pendingBatch {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars").foregroundStyle(Color.accentColor)
                Text("\(p.sample.count) sample edits are ready.").bold()
                ForEach(p.sample, id: \.self) { rel in
                    if let e = library.catalog[rel]?.edits.last {
                        AsyncImageView(url: library.root.appendingPathComponent(e), contentMode: .fill)
                            .frame(width: 44, height: 30).clipShape(RoundedRectangle(cornerRadius: 3))
                            .onTapGesture { nav.open(rel) }.help("Open \(rel)")
                    }
                }
                Spacer()
                Text(String(format: "Rest: %d photos ≈ $%.2f", p.remaining.count, p.estimateUSD)).foregroundStyle(.secondary)
                Button("Discard") { library.pendingBatch = nil }.controlSize(.small)
                Button("Edit the rest") { Task { await library.approvePendingBatch(economy: p.options.economy) } }
                    .controlSize(.small).buttonStyle(.borderedProminent).disabled(library.busy)
            }
            .font(.callout).padding(.horizontal, 12).padding(.vertical, 8).background(.bar)
        }
    }

    @ViewBuilder private var personBanner: some View {
        if let m = library.personMatches {
            HStack(spacing: 10) {
                AsyncImageView(url: library.thumbURL(m.anchor), contentMode: .fill).frame(width: 34, height: 34).clipShape(Circle())
                Text("Photos of \(m.label)").font(.headline)
                Text("\(m.rels.count) found, closest first · face matching runs on this Mac").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if naming {
                    TextField("Name", text: $personName).frame(width: 140).textFieldStyle(.roundedBorder)
                        .onSubmit { library.namePerson(in: m.anchor, name: personName); naming = false }
                } else {
                    Button("Name…") { personName = m.label == "this person" ? "" : m.label; naming = true }
                }
                Button("Select all") { nav.selection = Set(m.rels) }
                Button("Done") { library.personMatches = nil }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.bar)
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
                Button("Curate with Claude…") { aiCurateEstimate = library.aiCurateEstimate(folder: nav.folder); confirmAICurate = true }.disabled(!ClaudeClient.isConfigured)
                Divider()
                Button("Caption & keyword with Claude") { Task { await library.describe(rels: targetRels(list)) } }
                    .disabled(!ClaudeClient.isConfigured)
                Button("Name scenes with Claude") { Task { await library.nameScenes(folder: nav.folder) } }
                    .disabled(!ClaudeClient.isConfigured)
                Button("Write ratings for Lightroom (XMP)") { Task { await library.writeXMP(folder: nav.folder) } }
                Button("Rebuild thumbnails") { Task { await library.buildThumbnails(rels: nil, force: true) } }
            } label: { Label("Curate", systemImage: "sparkles.rectangle.stack") }
            .disabled(library.busy).help("Hide blurry shots and pick the best")

            if nav.viewer == nil, nav.compare == nil {
                Button { compareSelection(list) } label: { Label("Compare", systemImage: "rectangle.split.2x1") }
                    .disabled(!(2...4).contains(nav.selection.count))
                    .help("Compare the 2–4 selected photos side by side (C)")
            }
            if nav.viewer == nil, nav.compare == nil {
                Button { startReview(list) } label: { Label("Review", systemImage: "rectangle.stack.badge.play") }
                    .disabled(!list.contains { $0.flag == .none && !$0.isVideo })
                    .help("Step through photos you haven't decided on: P pick, X hide, 1–5 stars — it moves on by itself. Teaches curation your taste.")
            }
            Menu {
                Button("AI Edit…") { showEdit = true }
                Button("Enhance (restore)…") { showEnhance = true }
            } label: { Label("AI Edit", systemImage: "wand.and.stars") } primaryAction: { showEdit = true }
                .disabled(library.busy || list.isEmpty)
                .help("AI-develop the selection (or everything shown) into new copies · menu: Enhance (noise cleanup, face repair)")
            Menu {
                Button("Export smaller copies…") { showExport = true }
                Button("Make web gallery…") { showGallery = true }
                Divider()
                Button("Add to Photos album…") { albumTarget = .photos; albumName = defaultAlbumName }
                Button("Copy to NAS album…") { albumTarget = .nas; albumName = defaultAlbumName }
                Button("Upload to Google Photos album…") { albumTarget = .google; albumName = defaultAlbumName }
                Divider()
                ShareLink(items: (nav.selection.isEmpty ? list.prefix(200).map(\.rel) : Array(targetRels(list).prefix(200))).map { library.shareURL($0) }) {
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
                    Toggle("Stack bursts (show the best frame of each)", isOn: $stackBursts)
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
        let sizes = stackBursts ? stackSizeMap : [:]
        let flat = list.map(\.rel)
        let position = Dictionary(flat.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let byRel = Dictionary(list.map { ($0.rel, $0) }, uniquingKeysWith: { a, _ in a })
        let lib = library, sel = nav.selection, size = thumbSize, fill = thumbFill, open = expanded
        return Group {
            if list.isEmpty {
                emptyState.padding(.top, 80).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                PhotoGrid(
                    sections: sections.map { PhotoGrid.Section(key: $0.key, rels: $0.items.map(\.rel)) },
                    thumbSize: size, fill: fill, pinnedHeaders: multiDay,
                    renderToken: gridRenderToken,
                    controller: gridController,
                    cell: { rel in
                        guard let r = byRel[rel] else { return AnyView(Color.clear) }
                        let k = Self.stackKey(r)
                        return AnyView(ThumbCell(record: r, selected: sel.contains(rel), size: size, fill: fill,
                                                 stack: k.flatMap { sizes[$0] }.flatMap { $0 > 1 ? $0 : nil },
                                                 stackOpen: k.map(open.contains) ?? false)
                            .environmentObject(lib))
                    },
                    header: { i in
                        guard i < sections.count, multiDay else { return AnyView(EmptyView()) }
                        let section = sections[i]
                        return AnyView(HStack(spacing: 8) {
                            Text(section.title).font(.headline)
                            if let sub = section.subtitle { Text(sub).foregroundStyle(.secondary) }
                            Text("\(section.items.count)").foregroundStyle(.secondary)
                            Spacer()
                            if nav.folder == nil { Button("Open shoot") { nav.place = .shoot(section.key) }.buttonStyle(.link) }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.bar))
                    },
                    menu: { rel in byRel[rel].map { menuItems($0) } ?? [] },
                    onClick: { rel, count in
                        if count >= 2 { nav.open(rel) }
                        else if count == 1 { click(rel, in: list) }
                        else if !nav.selection.contains(rel) { nav.selection = [rel]; anchor = rel }   // right-click
                    },
                    onStackClick: { rel in
                        guard let r = byRel[rel], let k = Self.stackKey(r), (sizes[k] ?? 0) > 1 else { return false }
                        toggleStack(r); return true
                    },
                    onKey: { e in handleKey(e, sections: sections, list: list) },
                    onWillDisplay: { rel in prefetchAround(position[rel], in: flat) },
                    onWidth: { w in gridWidth = w }
                )
            }
        }
        .onChange(of: nav.jumpToSection) {
            if let j = nav.jumpToSection { gridController.scrollToSection(String(j.dropFirst("section-".count))); nav.jumpToSection = nil }
        }
        .onAppear {
            if let a = nav.selection.first { anchor = a; DispatchQueue.main.async { gridController.scrollTo(a, center: true) } }
        }
    }

    /// What changes a cell's look without changing which photos are listed.
    private var gridRenderToken: Int {
        var h = Hasher()
        h.combine(library.revision); h.combine(nav.selection); h.combine(expanded); h.combine(stackBursts)
        return h.finalize()
    }

    /// Grid keyboard: arrows move (⇧ extends), Return/Space open, P X U 0–5 flag and rate, C compare, S burst,
    /// + − size, Esc clears the selection.
    private func handleKey(_ e: NSEvent, sections: [GridSection], list: [PhotoRecord]) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) { return false }
        let flat = sections.flatMap { $0.items }.map(\.rel)
        switch e.keyCode {
        case 123, 124, 125, 126:   // ← → ↓ ↑
            guard !flat.isEmpty else { return false }
            let cur = anchor.flatMap { flat.firstIndex(of: $0) } ?? -1
            let step = e.keyCode == 123 ? -1 : e.keyCode == 124 ? 1 : e.keyCode == 126 ? -columns() : columns()
            let next = cur < 0 ? 0 : min(max(cur + step, 0), flat.count - 1)
            let rel = flat[next]
            if mods.contains(.shift), let a = anchor, let ai = flat.firstIndex(of: a) {
                nav.selection.formUnion(flat[min(ai, next)...max(ai, next)])
            } else {
                nav.selection = [rel]
            }
            anchor = rel
            gridController.scrollTo(rel)
            return true
        case 36, 76: if let a = anchor ?? nav.selection.first { nav.open(a) }; return true     // Return
        case 53: nav.selection = []; return true                                               // Esc
        default: break
        }
        let targets = Array(nav.selection)
        switch e.charactersIgnoringModifiers?.lowercased() {
        case "+", "=": thumbSize = min(480, thumbSize * 1.25)
        case "-", "_": thumbSize = max(110, thumbSize / 1.25)
        case "p": library.setFlag(.pick, for: targets)
        case "x": library.setFlag(.hidden, for: targets)
        case "u": library.setFlag(.none, for: targets)
        case "0": library.setRating(nil, for: targets)
        case let c? where ["1", "2", "3", "4", "5"].contains(c): library.setRating(Int(c), for: targets)
        case "c": compareSelection(list)
        case "s":
            if let a = anchor ?? nav.selection.first, let r = library.catalog[a] {
                if !stackBursts { stackBursts = true; expanded = [] }
                toggleStack(r)
            }
        case " ": if let first = anchor ?? nav.selection.first { nav.open(first) }
        default: return false
        }
        return true
    }

    private static let timeFormatter: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; return f }()

    /// Thumbnails a couple of rows past what's on screen, so scrolling never shows grey squares.
    private func prefetchAround(_ i: Int?, in flat: [String]) {
        guard let i, i % 8 == 0 else { return }
        let ahead = (i + 1)..<min(flat.count, i + 1 + max(24, columns() * 4))
        ImageCache.shared.prefetch(ahead.map { library.thumbURL(flat[$0]) })
    }

    struct GridSection { let key: String; let title: String; let subtitle: String?; let items: [PhotoRecord] }

    /// Days when browsing across shoots; scenes (routines/sets) inside a shoot.
    private func sectionsFor(_ list: [PhotoRecord]) -> [GridSection] {
        if nav.folder == nil {
            return Dictionary(grouping: list, by: \.folder).sorted { $0.key > $1.key }
                .map { GridSection(key: $0.key, title: Sidebar.dayTitle($0.key), subtitle: nil, items: $0.value) }
        }
        let names = library.sceneNames
        let tf = Self.timeFormatter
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

    private func compareSelection(_ list: [PhotoRecord]) {
        let order = list.map(\.rel).filter(nav.selection.contains)
        guard (2...4).contains(order.count) else {
            library.say("Select 2 to 4 photos to compare (⌘-click)"); return
        }
        nav.compare = order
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

    private func startReview(_ list: [PhotoRecord]) {
        let queue = list.filter { $0.flag == .none && !$0.isVideo }.map(\.rel)
        guard let first = queue.first(where: { nav.selection.contains($0) }) ?? queue.first else { return }
        nav.reviewList = queue
        nav.viewer = first
    }

    private func menuItems(_ r: PhotoRecord) -> [GridMenuItem] {
        let targets = nav.selection.contains(r.rel) ? Array(nav.selection) : [r.rel]
        var m: [GridMenuItem] = [.action("Open") { nav.open(r.rel) }]
        if nav.folder == nil { m.append(.action("Go to Shoot") { nav.place = .shoot(r.folder); nav.selection = [r.rel] }) }
        m.append(.separator)
        m.append(.action("Pick (P)") { library.setFlag(.pick, for: targets) })
        m.append(.action("Hide (X)") { library.setFlag(.hidden, for: targets) })
        m.append(.action("Clear flag (U)") { library.setFlag(.none, for: targets) })
        m.append(.submenu("Rating", (1...5).map { n in .action(String(repeating: "★", count: n)) { library.setRating(n, for: targets) } }
                          + [.action("No rating") { library.setRating(nil, for: targets) }]))
        if (2...4).contains(targets.count) { m.append(.action("Compare (C)") { nav.compare = targets }) }
        if targets.count == 1 && !r.isVideo {
            m.append(.action("Photos of This Person") { Task { _ = await library.findPerson(in: r.rel) } })
        }
        if let k = Self.stackKey(r), (stackSizeMap[k] ?? 0) > 1 {
            m.append(.action(expanded.contains(k) || !stackBursts ? "Collapse burst (S)" : "Expand burst (S)") {
                if !stackBursts { stackBursts = true; expanded = [] } else { toggleStack(r) }
            })
        }
        m.append(.separator)
        m.append(.action("AI Edit…") { nav.selection = Set(targets); showEdit = true })
        m.append(.action("Enhance (restore)…") { nav.selection = Set(targets); showEnhance = true })
        if targets.count == 1 && !r.isVideo {
            if r.scene != nil {
                m.append(.action("AI Edit This Scene (best frame → all, ≈ $0.05)", enabled: ClaudeClient.isConfigured && !library.busy) {
                    var o = AIEditOptions(); o.preset = "Natural pro"
                    Task { await library.aiEditScene(of: r.rel, options: o) }
                })
            }
            m.append(.action("Try 3 Looks…", enabled: ClaudeClient.isConfigured && !library.busy) { looksFor = LooksTarget(rel: r.rel) })
        }
        if let rc = library.copiedRecipe {
            m.append(.action("Paste Edit Settings to \(targets.count) (free)  ⇧⌘V") { Task { await library.applyRecipe(rc, to: targets) } })
        }
        if let e = r.edits.last(where: { !Catalog.isVideo($0) }) {
            m.append(.action("Copy Edit Settings  ⇧⌘C") { library.copiedRecipe = library.recipe(forEdit: e) })
        }
        m.append(.action("Export…") { nav.selection = Set(targets); showExport = true })
        m.append(.separator)
        m.append(.action("Show original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([library.originalURL(r.rel)]) })
        let url = library.shareURL(r.rel)
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
        m.append(.submenu("Open With", apps.isEmpty ? [.action("No apps found", enabled: false) {}] : apps.map { app in
            .action(FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")) {
                NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            }
        }))
        return m
    }
}

struct ThumbCell: View {
    @EnvironmentObject var library: LibraryEngine
    let record: PhotoRecord
    let selected: Bool
    let size: Double
    var fill = true
    var stack: Int? = nil          // burst size when stacked
    var stackOpen = false
    var onStack: () -> Void = {}

    var body: some View {
        Color.black.opacity(0.25)
            .frame(maxWidth: .infinity)
            .frame(height: fill ? size : size * 0.75)
            .overlay {
                AsyncImageView(url: library.thumbURL(record.rel), contentMode: fill ? .fill : .fit, reloadKey: library.revision)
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
            .overlay(alignment: .bottom) {
                HStack(spacing: 3) {
                    if let n = record.rating {
                        Text(String(repeating: "★", count: n)).font(.caption2).foregroundStyle(.yellow)
                            .padding(.horizontal, 5).padding(.vertical, 2).background(.black.opacity(0.6), in: Capsule())
                    }
                    Spacer(minLength: 0)
                    if let n = stack {
                        Button(action: onStack) {
                            Label("\(n)", systemImage: stackOpen ? "rectangle.stack.badge.minus" : "rectangle.stack")
                                .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.65), in: Capsule())
                        }.buttonStyle(.plain)
                    }
                }
                .padding(5)
            }
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(selected ? Color.accentColor : .clear, lineWidth: 3).padding(-2))
            .contentShape(Rectangle())
            // No .help() tooltips on cells or badges: every tooltip is a tracking area that AppKit re-hit-tests on
            // each scroll frame, which took ~85% of the frame time on a 3,600-photo grid. Details live in the viewer.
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
            .accessibilityLabel(help)
    }
}

