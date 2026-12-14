import SwiftUI
import AppKit

/// Where the user is in the app. One shared object drives the sidebar, the menus, ⌘K and the HTTP API.
@MainActor
final class Navigator: ObservableObject {
    enum Place: Hashable {
        case importer
        case collection(LibraryFilter)
        case shoot(String)

        var key: String {
            switch self {
            case .importer: return "import"
            case .collection(let f): return "c:" + f.rawValue
            case .shoot(let d): return "d:" + d
            }
        }
        init?(key: String) {
            if key == "import" { self = .importer }
            else if key.hasPrefix("c:"), let f = LibraryFilter(rawValue: String(key.dropFirst(2))) { self = .collection(f) }
            else if key.hasPrefix("d:") { self = .shoot(String(key.dropFirst(2))) }
            else if key == "library" { self = .collection(.all) }
            else { return nil }
        }
    }

    @Published var place: Place {
        didSet {
            guard place != oldValue else { return }
            if !navigatingHistory { back.append(oldValue); forward.removeAll() }
            SyncEngine.defaults.set(place.key, forKey: "uiNav")
            viewer = nil
            scope = .all
            selection = []
        }
    }
    /// Filter inside a shoot (All / Best / Picks / …).
    @Published var scope: LibraryFilter = .all
    /// The photo open in the viewer (nil = grid).
    @Published var viewer: String? { didSet { if viewer == nil { reviewList = nil } } }
    /// Review mode: the unflagged photos being stepped through (P / X / 1–5 move on automatically).
    @Published var reviewList: [String]?
    @Published var selection = Set<String>()
    @Published var showPalette = false
    @Published var showAssistant = false
    @Published var showShortcuts = false
    @Published var jumpToSection: String?
    @Published var compare: [String]?
    @Published var query = ""

    private var back: [Place] = []
    private var forward: [Place] = []
    private var navigatingHistory = false
    var canGoBack: Bool { viewer != nil || !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    init() {
        place = Place(key: SyncEngine.defaults.string(forKey: "uiNav") ?? "") ?? .importer
        NotificationCenter.default.addObserver(forName: .r5Navigate, object: nil, queue: .main) { [weak self] n in
            guard let key = n.object as? String, let p = Place(key: key) else { return }
            Task { @MainActor in self?.place = p }
        }
    }

    /// The folder + filter the library grid shows for the current place.
    var folder: String? { if case .shoot(let d) = place { return d }; return nil }
    var filter: LibraryFilter {
        switch place {
        case .collection(let f): return f
        case .shoot: return scope
        case .importer: return .all
        }
    }

    func goBack() {
        if viewer != nil { viewer = nil; return }
        guard let p = back.popLast() else { return }
        forward.append(place)
        navigatingHistory = true; place = p; navigatingHistory = false
    }

    func goForward() {
        guard let p = forward.popLast() else { return }
        back.append(place)
        navigatingHistory = true; place = p; navigatingHistory = false
    }

    func open(_ rel: String) {
        // Reveal the photo where it lives if the current view doesn't contain it.
        viewer = rel
        selection = [rel]
    }
}

extension Notification.Name {
    /// Object: a navigator place key ("import", "c:best", "d:2026-12-12").
    static let r5Navigate = Notification.Name("r5Navigate")
}

// MARK: - Main window

struct MainView: View {
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var nav: Navigator

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            Group {
                switch nav.place {
                case .importer: ImportView()
                default: LibraryView()
                }
            }
        }
        .inspector(isPresented: $nav.showAssistant) {
            AssistantPanel().inspectorColumnWidth(min: 320, ideal: 380, max: 560)
        }
        .sheet(isPresented: $nav.showPalette) { CommandPalette() }
        .sheet(isPresented: $nav.showShortcuts) { ShortcutsSheet() }
        .overlay(alignment: .bottom) {
            if let m = library.lastMessage, library.job == nil {
                Text(m).font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var nav: Navigator

    private var nasRoot: URL? {
        engine.nasTarget.flatMap { t in t.mountedRoot().map { t.subpath.isEmpty ? $0 : $0.appendingPathComponent(t.subpath, isDirectory: true) } }
    }
    private var onNAS: Bool { library.catalog.root.standardizedFileURL != engine.destination.standardizedFileURL }

    private var newFiles: Int { engine.stats.values.reduce(0) { $0 + $1.newFiles } }

    private func count(_ f: LibraryFilter) -> Int {
        _ = library.revision
        return library.memoized("count|\(f.rawValue)") { library.catalog.records.values.reduce(0) { $0 + (f.matches($1) ? 1 : 0) } }
    }

    var body: some View {
        List(selection: Binding<Navigator.Place?>(get: { nav.place }, set: { if let p = $0 { nav.place = p } })) {
            Section {
                HStack {
                    Label(engine.syncing ? (engine.progress.phase == "Downloading" ? "Importing…" : "Working…") : "Import", systemImage: engine.sources.isEmpty ? "camera" : "camera.fill")
                    Spacer()
                    if engine.syncing {
                        ProgressView(value: Double(engine.progress.index), total: Double(max(engine.progress.total, 1)))
                            .frame(width: 44).controlSize(.small)
                    }
                }
                .badge(engine.syncing ? 0 : newFiles)
                .tag(Navigator.Place.importer)
            }
            Section {
                row(.all, "All Photos", "photo.on.rectangle")
                row(.best, "Best of Set", "crown")
                row(.picks, "Picks", "star")
                row(.edited, "Edited", "wand.and.stars")
                if count(.videos) > 0 { row(.videos, "Videos", "video") }
                row(.hidden, "Hidden", "eye.slash")
            } header: {
                HStack {
                    Text(onNAS ? "Library on NAS" : "Library")
                    Spacer()
                    if let nasRoot {
                        Menu {
                            Button("This Mac (\(engine.destination.lastPathComponent))") { library.setRoot(engine.destination) }
                                .disabled(!onNAS)
                            Button("NAS (\(nasRoot.lastPathComponent)): everything backed up, including older shoots") { library.setRoot(nasRoot) }
                                .disabled(onNAS)
                        } label: { Image(systemName: onNAS ? "externaldrive.connected.to.line.below.fill" : "laptopcomputer") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Browse the library on this Mac or on the NAS. Thumbnails for the NAS are kept on this Mac.")
                    }
                }
            }
            Section {
                ForEach(shoots) { sh in
                    if sh.folders.count == 1 {
                        dayRow(sh.folders[0], title: sh.name ?? Self.dayTitle(sh.folders[0]), subtitle: sh.name == nil ? nil : Self.dayTitle(sh.folders[0]), shoot: sh)
                    } else {
                        DisclosureGroup {
                            ForEach(sh.folders.reversed(), id: \.self) { f in dayRow(f, title: Self.dayTitle(f), subtitle: nil, shoot: sh) }
                        } label: {
                            Label { VStack(alignment: .leading, spacing: 0) { Text(sh.title); if sh.name != nil { Text(Shoot.dateLabel(sh.folders)).font(.caption2).foregroundStyle(.secondary) } } }
                                icon: { Image(systemName: "calendar.badge.clock") }
                                .contextMenu { shootMenu(sh) }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Shoots")
                    Spacer()
                    if shoots.contains(where: { $0.name == nil }) && ClaudeClient.isConfigured {
                        Button { Task { await library.nameShoots() } } label: { Image(systemName: "sparkles") }
                            .buttonStyle(.borderless).disabled(library.busy)
                            .help("Name shoots with Claude (≈ $0.01 each), e.g. “Nutcracker dress rehearsal”")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) { VStack(spacing: 0) { updateBanner; activity } }
        .alert("Rename shoot", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Save") { if let r = renaming { library.renameShoot(r.id, to: newName) }; renaming = nil }
            Button("Use dates", role: .destructive) { if let r = renaming { library.renameShoot(r.id, to: nil) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    @State private var renaming: Shoot?
    @State private var newName = ""
    @ObservedObject private var updater = Updater.shared
    private var shoots: [Shoot] { _ = library.revision; return library.shoots }

    private func dayRow(_ folder: String, title: String, subtitle: String?, shoot: Shoot) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).lineLimit(1)
                if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary) }
            }
        } icon: { Image(systemName: "calendar") }
            .badge(library.visibleCounts[folder] ?? 0)
            .tag(Navigator.Place.shoot(folder))
            .help(folder)
            .contextMenu { shootMenu(shoot) }
    }

    @ViewBuilder private func shootMenu(_ sh: Shoot) -> some View {
        Button("Rename Shoot…") { newName = sh.name ?? ""; renaming = sh }
        Button("Name Unnamed Shoots with Claude") { Task { await library.nameShoots() } }
            .disabled(library.busy || !ClaudeClient.isConfigured)
    }

    @ViewBuilder private var updateBanner: some View {
        if updater.updateAvailable, let l = updater.latest {
            HStack {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                Text("R5 Sync \(l.version) is available").font(.caption)
                Spacer()
                Button("Get it") { updater.openDownload() }.controlSize(.small)
            }
            .padding(10).background(.bar)
        }
    }

    private func row(_ f: LibraryFilter, _ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon).badge(count(f)).tag(Navigator.Place.collection(f))
    }

    /// Always-visible progress of whatever is running, wherever you are.
    @ViewBuilder private var activity: some View {
        if library.job != nil {
            JobProgressView(monitor: library.jobMonitor) { library.cancel() }
        } else if engine.syncing {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(engine.progress.phase == "Downloading" ? "Importing" : engine.progress.phase) \(engine.progress.index) of \(engine.progress.total)").font(.caption).lineLimit(1)
                ProgressView(value: Double(engine.progress.index), total: Double(max(engine.progress.total, 1))).controlSize(.small)
            }
            .padding(10).background(.bar)
            .onTapGesture { nav.place = .importer }
        }
    }

    private static let dayParser: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()
    private static let dayFormatter: DateFormatter = {
        let o = DateFormatter(); o.setLocalizedDateFormatFromTemplate("EEE MMM d yyyy"); return o
    }()
    static func dayTitle(_ folder: String) -> String {
        guard let d = dayParser.date(from: folder) else { return folder }
        if Calendar.current.isDateInToday(d) { return "Today" }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday" }
        return dayFormatter.string(from: d)
    }
}

// MARK: - Menu commands

struct NavigationCommands: Commands {
    @ObservedObject var nav: Navigator
    let library: LibraryEngine

    var body: some Commands {
        // ⌘Z undoes flag and rating changes, except while typing (then it's normal text undo).
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") {
                if NSApp.keyWindow?.firstResponder is NSText { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) }
                else { library.undo() }
            }.keyboardShortcut("z")
            Button("Redo") {
                if NSApp.keyWindow?.firstResponder is NSText { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }
                else { library.redo() }
            }.keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy Edit Settings") {
                if let v = nav.viewer, let e = library.catalog[v]?.edits.last, let r = library.recipe(forEdit: e) {
                    library.copiedRecipe = r; library.say("Edit settings copied from \(URL(fileURLWithPath: e).lastPathComponent)")
                } else { library.say("Open an edited photo to copy its settings") }
            }.keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Paste Edit Settings") {
                guard let r = library.copiedRecipe else { return }
                let targets = nav.viewer.map { [$0] } ?? Array(nav.selection)
                guard !targets.isEmpty else { library.say("Select photos to paste onto"); return }
                Task { await library.applyRecipe(r, to: targets) }
            }.keyboardShortcut("v", modifiers: [.command, .shift]).disabled(library.copiedRecipe == nil)
        }
        CommandMenu("Go") {
            Button("Import") { nav.place = .importer }.keyboardShortcut("1")
            Button("All Photos") { nav.place = .collection(.all) }.keyboardShortcut("2")
            Button("Best of Set") { nav.place = .collection(.best) }.keyboardShortcut("3")
            Button("Picks") { nav.place = .collection(.picks) }.keyboardShortcut("4")
            Button("Edited") { nav.place = .collection(.edited) }.keyboardShortcut("5")
            Button("Hidden") { nav.place = .collection(.hidden) }.keyboardShortcut("6")
            Divider()
            Button("Back") { nav.goBack() }.keyboardShortcut("[").disabled(!nav.canGoBack)
            Button("Forward") { nav.goForward() }.keyboardShortcut("]").disabled(!nav.canGoForward)
            Divider()
            Button("Jump to…") { nav.showPalette = true }.keyboardShortcut("k")
            Button(nav.showAssistant ? "Hide Claude" : "Ask Claude") { nav.showAssistant.toggle() }.keyboardShortcut("j")
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { nav.showShortcuts = true }.keyboardShortcut("/")
        }
    }
}

// MARK: - ⌘K palette

struct CommandPalette: View {
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var nav: Navigator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @State private var text = ""
    @State private var index = 0
    @FocusState private var focused: Bool

    struct Item: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let icon: String
        let run: () -> Void
    }

    private var items: [Item] {
        var all: [Item] = [
            .init(title: "Import", subtitle: "Cameras and cards", icon: "camera") { nav.place = .importer },
            .init(title: "All Photos", subtitle: "Library", icon: "photo.on.rectangle") { nav.place = .collection(.all) },
            .init(title: "Best of Set", subtitle: "Library", icon: "crown") { nav.place = .collection(.best) },
            .init(title: "Picks", subtitle: "Library", icon: "star") { nav.place = .collection(.picks) },
            .init(title: "Edited", subtitle: "Library", icon: "wand.and.stars") { nav.place = .collection(.edited) },
            .init(title: "Videos", subtitle: "Library", icon: "video") { nav.place = .collection(.videos) },
            .init(title: "Hidden", subtitle: "Library", icon: "eye.slash") { nav.place = .collection(.hidden) },
        ]
        for f in library.catalog.folders {
            all.append(.init(title: Sidebar.dayTitle(f.name), subtitle: "Shoot · \(f.count) photos", icon: "calendar") { nav.place = .shoot(f.name) })
        }
        all += [
            .init(title: "Sync now", subtitle: "Action", icon: "arrow.down.circle") { engine.sync() },
            .init(title: "Curate", subtitle: "Action · on this Mac", icon: "sparkles.rectangle.stack") {
                Task { await library.curate(folder: nav.folder, ai: false) }
            },
            .init(title: "Ask Claude", subtitle: "Action", icon: "bubble.left.and.text.bubble.right") { nav.showAssistant = true },
            .init(title: "Settings", subtitle: "Action", icon: "gearshape") { openSettings() },
        ]
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        var hits = all.filter { $0.title.lowercased().contains(q) || $0.subtitle.lowercased().contains(q) }
        if q.count >= 2 {
            for r in library.search(q).prefix(12) {
                let rel = r.rel
                hits.append(.init(title: r.name, subtitle: [r.caption, r.ai?.note, r.auto?.label].compactMap { $0 }.first ?? r.folder,
                                  icon: r.isVideo ? "video" : "photo") {
                    nav.place = .shoot(r.folder); nav.open(rel)
                })
            }
        }
        return hits
    }

    var body: some View {
        let list = items
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Jump to a shoot, collection, photo or action…", text: $text)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit { run(list) }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                            HStack(spacing: 10) {
                                Image(systemName: item.icon).frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title)
                                    Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if i == index { Image(systemName: "return").foregroundStyle(.secondary) }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(i == index ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                            .onTapGesture { index = i; run(list) }
                            .id(i)
                        }
                        if list.isEmpty { Text("No matches").foregroundStyle(.secondary).padding() }
                    }
                    .padding(6)
                }
                .onChange(of: index) { proxy.scrollTo(index) }
            }
        }
        .frame(width: 560, height: 420)
        .onAppear { focused = true }
        .onChange(of: text) { index = 0 }
        .onKeyPress(.downArrow) { index = min(index + 1, max(list.count - 1, 0)); return .handled }
        .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
    }

    private func run(_ list: [Item]) {
        guard list.indices.contains(index) else { return }
        let item = list[index]
        dismiss()
        DispatchQueue.main.async { item.run() }
    }
}


struct ShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let groups: [(String, [(String, String)])] = [
        ("Anywhere", [("⌘K", "Jump to a shoot, collection, photo or action"), ("⌘1 … ⌘6", "Import, All Photos, Best, Picks, Edited, Hidden"),
                      ("⌘[  ⌘]", "Back / forward"), ("⌘J", "Ask Claude"), ("⌘F", "Search"), ("⌘,", "Settings")]),
        ("Grid", [("Arrows", "Move selection (⇧ to extend)"), ("Return / Space / double-click", "Open"), ("P  X  U", "Pick, hide, back to automatic"),
                  ("1 … 5,  0", "Star rating, clear rating"), ("C", "Compare the 2–4 selected photos"), ("S", "Expand / collapse a burst stack"),
                  ("⌘Z  ⇧⌘Z", "Undo / redo flags and ratings"),
                  ("+  −", "Bigger / smaller thumbnails"), ("⌘-click, ⇧-click", "Multi-select"), ("Esc", "Clear selection")]),
        ("Viewer", [("← →  or  ↑ ↓", "Previous / next photo"), ("P  X", "Pick or hide, then next"), ("U", "Back to automatic"),
                    ("1 … 5,  0", "Star rating, clear rating"), ("E", "AI edit"), ("H", "Enhance (restore)"),
                    ("\\ (hold)", "Before: show the original while viewing an edit"), ("Y", "Before / after side by side"),
                    ("Esc / Space", "Back to the grid"), ("+  −  Z", "Zoom in, out, toggle fit / actual pixels"),
                    ("Pinch, ⌘/⌥-scroll, double-click", "Zoom with the mouse"), ("Drag", "Pan when zoomed")]),
        ("Compare", [("← →  Tab", "Move focus"), ("P  X  U  1–5", "Flag or rate the focused photo"), ("+  −  Z", "Zoom all together"),
                     ("Return", "Open the focused photo"), ("Esc / C", "Back to the grid")]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keyboard Shortcuts").font(.title2.bold())
            ForEach(groups, id: \.0) { g in
                VStack(alignment: .leading, spacing: 6) {
                    Text(g.0).font(.headline)
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        ForEach(g.1, id: \.0) { k in
                            GridRow {
                                Text(k.0).font(.callout.monospaced()).foregroundStyle(.secondary)
                                Text(k.1).font(.callout)
                            }
                        }
                    }
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24).frame(width: 560)
    }
}


/// Sidebar progress bar for the running library job; observes only the job monitor.
struct JobProgressView: View {
    @ObservedObject var monitor: JobMonitor
    let cancel: () -> Void
    var body: some View {
        if let job = monitor.job {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.title).font(.caption).lineLimit(1)
                HStack {
                    ProgressView(value: Double(job.index), total: Double(max(job.total, 1))).controlSize(.small)
                    Button(action: cancel) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).help("Cancel")
                }
            }
            .padding(10).background(.bar)
        }
    }
}

/// One-line job progress for menus.
struct JobProgressLine: View {
    @ObservedObject var monitor: JobMonitor
    var body: some View { if let j = monitor.job { Text("\(j.title) \(j.index)/\(j.total)") } }
}
