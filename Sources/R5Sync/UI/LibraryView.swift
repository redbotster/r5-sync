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
    @EnvironmentObject var assistant: LibraryAssistant
    @State private var folder: String? = nil
    @State private var filter: LibraryFilter = .all
    @State private var query = ""
    @State private var selection = Set<String>()
    @State private var anchor: String?
    @State private var thumbSize: Double = 170
    @State private var viewer: String?
    @State private var showEdit = false
    @State private var showExport = false
    @State private var showAssistant = false
    @State private var confirmAICurate = false
    @FocusState private var gridFocused: Bool

    private var items: [PhotoRecord] {
        _ = library.revision
        return query.isEmpty ? library.records(folder: folder, filter: filter)
                             : library.search(query, folder: folder, filter: filter)
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            VStack(spacing: 0) {
                if let job = library.job { jobBar(job) }
                grid
            }
            .toolbar { toolbar }
            .searchable(text: $query, placement: .toolbar, prompt: "Search captions, tags, notes…")
        }
        .inspector(isPresented: $showAssistant) {
            AssistantPanel().inspectorColumnWidth(min: 320, ideal: 380, max: 560)
        }
        .sheet(item: Binding(get: { viewer.map(ViewerID.init) }, set: { viewer = $0?.id })) { v in
            PhotoViewer(rels: items.map(\.rel), current: v.id)
                .frame(minWidth: 1000, minHeight: 700)
        }
        .sheet(isPresented: $showEdit) { AIEditSheet(targets: targetRels) }
        .sheet(isPresented: $showExport) { ExportSheet(targets: targetRels) }
        .confirmationDialog("Curate with Claude?", isPresented: $confirmAICurate) {
            Button("Run AI curation") { Task { await library.curate(folder: folder, ai: true) } }
        } message: {
            let e = library.aiCurateEstimate(folder: folder)
            Text(String(format: "Claude will review %d photos: a second opinion on hidden frames, ranking each burst, and choosing the best of the set. Estimated cost ≈ $%.2f.", e.images, e.usd))
        }
    }

    /// Selection if any, otherwise everything currently shown.
    private var targetRels: [String] { selection.isEmpty ? items.map(\.rel) : items.map(\.rel).filter(selection.contains) }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: Binding(get: { folder ?? "__all" }, set: { folder = $0 == "__all" ? nil : $0; selection = [] })) {
            Section("Library") {
                Label("All photos", systemImage: "photo.on.rectangle").tag("__all")
            }
            Section("Shoots") {
                ForEach(library.catalog.folders, id: \.name) { f in
                    HStack {
                        Label(f.name, systemImage: "calendar")
                        Spacer()
                        Text("\(f.count)").foregroundStyle(.secondary).monospacedDigit()
                    }.tag(f.name)
                }
            }
            Section("Show") {
                Picker("Filter", selection: $filter) {
                    ForEach(LibraryFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup).labelsHidden()
            }
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 210)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Menu {
                Button("Curate on this Mac (free)") { Task { await library.curate(folder: folder, ai: false) } }
                Button("Curate with Claude…") { confirmAICurate = true }.disabled(!ClaudeClient.isConfigured)
                Divider()
                Button("Caption & keyword with Claude") { Task { await library.describe(rels: targetRels) } }
                    .disabled(!ClaudeClient.isConfigured)
                Button("Write ratings for Lightroom (XMP)") { Task { await library.writeXMP(folder: folder) } }
                Button("Rebuild thumbnails") { Task { await library.buildThumbnails(rels: nil, force: true) } }
            } label: { Label("Curate", systemImage: "sparkles.rectangle.stack") }
            .disabled(library.busy)

            Button { showEdit = true } label: { Label("AI Edit", systemImage: "wand.and.stars") }
                .disabled(library.busy || items.isEmpty)
                .help("AI-develop the selection (or everything shown) into new copies")
            Button { showExport = true } label: { Label("Export", systemImage: "square.and.arrow.up.on.square") }
                .disabled(library.busy || items.isEmpty)
                .help("Make smaller copies into an Exports folder")
            Slider(value: $thumbSize, in: 110...320).frame(width: 110).help("Thumbnail size")
            Button { showAssistant.toggle() } label: { Label("Ask Claude", systemImage: "bubble.left.and.text.bubble.right") }
                .help("Tell Claude what to do with your photos")
        }
    }

    private func jobBar(_ job: LibraryJob) -> some View {
        HStack(spacing: 10) {
            ProgressView(value: Double(job.index), total: Double(max(job.total, 1))).frame(maxWidth: 260)
            Text("\(job.title) \(job.index)/\(job.total)").lineLimit(1)
            if job.failed > 0 { Text("· \(job.failed) failed").foregroundStyle(.orange) }
            if job.costUSD > 0 { Text(String(format: "· $%.2f", job.costUSD)).foregroundStyle(.secondary) }
            Spacer()
            Button("Cancel") { library.cancel() }
        }
        .font(.callout).padding(.horizontal, 12).padding(.vertical, 6).background(.bar)
    }

    // MARK: Grid

    private var grid: some View {
        let list = items
        return ScrollView {
            if list.isEmpty {
                ContentUnavailableView(filter == .hidden ? "Nothing hidden" : "No photos",
                                       systemImage: "photo",
                                       description: Text(library.catalog.records.isEmpty ? "Sync from the Import tab first." : "Try another filter."))
                    .padding(.top, 80)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: thumbSize, maximum: thumbSize * 1.4), spacing: 6)], spacing: 6) {
                ForEach(list) { r in
                    ThumbCell(record: r, selected: selection.contains(r.rel), size: thumbSize)
                        .onTapGesture(count: 2) { viewer = r.rel }
                        .onTapGesture { click(r.rel, in: list) }
                        .contextMenu { contextMenu(r) }
                }
            }
            .padding(8)
        }
        .focusable()
        .focused($gridFocused)
        .focusEffectDisabled()
        .onKeyPress(characters: .init(charactersIn: "pxu ")) { press in
            let targets = selection.isEmpty ? [] : Array(selection)
            switch press.characters {
            case "p": library.setFlag(.pick, for: targets)
            case "x": library.setFlag(.hidden, for: targets)
            case "u": library.setFlag(.none, for: targets)
            case " ": if let first = selection.first { viewer = first }
            default: return .ignored
            }
            return .handled
        }
        .onKeyPress(.escape) { selection = []; return .handled }
        .onAppear { gridFocused = true }
        .overlay(alignment: .bottomLeading) {
            Text(selection.isEmpty ? "\(list.count) photos" : "\(selection.count) of \(list.count) selected · P pick · X hide · U clear · Space view")
                .font(.caption).padding(6).background(.thinMaterial, in: Capsule()).padding(8)
        }
    }

    private func click(_ rel: String, in list: [PhotoRecord]) {
        gridFocused = true
        let mods = NSEvent.modifierFlags
        if mods.contains(.command) {
            if selection.contains(rel) { selection.remove(rel) } else { selection.insert(rel) }
            anchor = rel
        } else if mods.contains(.shift), let a = anchor,
                  let i = list.firstIndex(where: { $0.rel == a }), let j = list.firstIndex(where: { $0.rel == rel }) {
            selection = Set(list[min(i, j)...max(i, j)].map(\.rel))
        } else {
            selection = [rel]; anchor = rel
        }
    }

    @ViewBuilder
    private func contextMenu(_ r: PhotoRecord) -> some View {
        let targets = selection.contains(r.rel) ? Array(selection) : [r.rel]
        Button("Open") { viewer = r.rel }
        Divider()
        Button("Pick (P)") { library.setFlag(.pick, for: targets) }
        Button("Hide (X)") { library.setFlag(.hidden, for: targets) }
        Button("Clear flag (U)") { library.setFlag(.none, for: targets) }
        Divider()
        Button("AI Edit…") { selection = Set(targets); showEdit = true }
        Button("Export…") { selection = Set(targets); showExport = true }
        Divider()
        Button("Show original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([library.originalURL(r.rel)]) }
    }
}

private struct ViewerID: Identifiable { let id: String }

struct ThumbCell: View {
    @EnvironmentObject var library: LibraryEngine
    let record: PhotoRecord
    let selected: Bool
    let size: Double

    var body: some View {
        ZStack(alignment: .topLeading) {
            AsyncImageView(url: library.thumbURL(record.rel), contentMode: .fit)
                .frame(height: size * 0.75)
                .frame(maxWidth: .infinity)
                .opacity(record.isHidden ? 0.45 : 1)
            HStack(spacing: 3) {
                if record.isBest { badge("crown.fill", .yellow) }
                else if record.isPick { badge("star.fill", .yellow) }
                if record.isHidden { badge("eye.slash.fill", .red) }
                if !record.edits.isEmpty { badge("wand.and.stars", .purple) }
                if record.flag != .none { badge("hand.raised.fill", .blue) }
            }
            .padding(4)
        }
        .padding(3)
        .background(selected ? Color.accentColor.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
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

    private func badge(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol).font(.caption2.weight(.bold)).foregroundStyle(color)
            .padding(3).background(.black.opacity(0.55), in: Circle())
    }
}
