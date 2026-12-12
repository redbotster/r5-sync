import SwiftUI
import AppKit

struct R5SyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var engine = SyncEngine()
    @StateObject private var library: LibraryEngine
    @StateObject private var assistant: LibraryAssistant
    @StateObject private var nav = Navigator()

    init() {
        let lib = LibraryEngine(root: SyncEngine.savedDestination)
        _library = StateObject(wrappedValue: lib)
        _assistant = StateObject(wrappedValue: LibraryAssistant(library: lib))
    }

    var body: some Scene {
        Window("R5 Sync", id: "main") {
            MainView()
                .environmentObject(engine)
                .environmentObject(library)
                .environmentObject(assistant)
                .environmentObject(nav)
                .frame(minWidth: 960, minHeight: 640)
                .onAppear {
                    engine.start()
                    library.log = engine
                    library.refresh()
                    engine.onSyncFinished = { [weak library] r in library?.afterSync(copied: r.copied) }
                    engine.onDestinationChanged = { [weak library] url in library?.setRoot(url) }
                    appDelegate.control = ControlServer(engine: engine, library: library, assistant: assistant)
                    appDelegate.control?.start()
                }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1360, height: 880)
        .commands { NavigationCommands(nav: nav) }

        Settings {
            AISettingsView().environmentObject(library)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var control: ControlServer?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)   // needed when launched as a bare SwiftPM binary
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ImportView: View {
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var nav: Navigator
    @State private var showLog = true

    private var totalNew: (Int, Int64) {
        engine.stats.values.reduce((0, 0)) { ($0.0 + $1.newFiles, $0.1 + $1.newBytes) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                sourcesSection
                syncSection
                if let r = engine.lastResult, r.copied > 0, !engine.syncing { doneCard(r) }
                GroupBox {
                    VStack(alignment: .leading, spacing: 18) {
                        destinationSection
                        Divider()
                        nasSection
                    }
                    .padding(8)
                }
                DisclosureGroup(isExpanded: $showLog) { logSection.frame(height: 220).padding(.top, 6) } label: {
                    Text("Activity").font(.headline)
                }
            }
            .padding(24)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Import")
        .navigationSubtitle(engine.sources.isEmpty ? "No camera or card" : engine.sources.map(\.displayName).joined(separator: ", "))
    }

    /// After a sync: jump straight to the new photos.
    private func doneCard(_ r: SyncResult) -> some View {
        let newest = library.catalog.folders.first?.name
        return HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Imported \(r.copied) file\(r.copied == 1 ? "" : "s")").font(.headline)
                Text(r.failed > 0 ? "\(r.failed) failed — see Activity" : "Thumbnails and curation run automatically.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let newest {
                Button("View photos") { nav.place = .shoot(newest) }.buttonStyle(.borderedProminent)
                Button("Best of shoot") { nav.place = .shoot(newest); nav.scope = .best }
            }
        }
        .padding(14)
        .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Sources

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sources").font(.headline)
            if engine.sources.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "camera.badge.ellipsis").font(.title).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(engine.diagnosis == nil ? "No camera or card found" : "Camera not responding").font(.body.weight(.medium))
                        Text("Connect the R5 over USB-C and turn it on, or insert a card in a reader.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            }
            if let d = engine.diagnosis {
                Label(d, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            ForEach(engine.sources, id: \.id) { src in
                SourceRow(source: src, stats: engine.stats[src.id])
            }
        }
    }

    // MARK: Destination

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Destination").font(.headline)
            HStack {
                Image(systemName: "folder.fill").foregroundStyle(.blue)
                Text(engine.destination.path).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Show in Finder") {
                    try? FileManager.default.createDirectory(at: engine.destination, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(engine.destination)
                }
                Button("Change…") { chooseFolder() }.disabled(engine.syncing)
            }
            HStack(spacing: 12) {
                Picker("Photos to sync:", selection: $engine.rangePreset) {
                    ForEach(RangePreset.allCases) { Text($0.title).tag($0) }
                }
                .fixedSize()
                if engine.rangePreset == .custom {
                    DatePicker("From", selection: $engine.customSince).labelsHidden()
                    Text("to")
                    DatePicker("To", selection: $engine.customUntil).labelsHidden()
                }
            }
            .disabled(engine.syncing)
            HStack(spacing: 20) {
                Toggle("Sort into date folders (YYYY-MM-DD)", isOn: $engine.organizeByDate)
                Toggle("Auto-sync when connected", isOn: $engine.autoSync)
            }
            .toggleStyle(.checkbox).disabled(engine.syncing)
        }
    }

    // MARK: NAS

    private var nasSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("NAS backup").font(.headline)
            HStack {
                Image(systemName: "externaldrive.connected.to.line.below.fill").foregroundStyle(.purple)
                Text(engine.nasStatusText).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(engine.nasTarget == nil ? .secondary : .primary)
                Spacer()
                Button("Copy to NAS now") { Task { await engine.mirrorNow() } }
                    .disabled(engine.nasTarget == nil || engine.syncing)
                Button(engine.nasTarget == nil ? "Set up…" : "Change…") { chooseNAS() }.disabled(engine.syncing)
            }
            Toggle("Copy to the NAS after every sync", isOn: $engine.nasEnabled)
                .toggleStyle(.checkbox).disabled(engine.nasTarget == nil || engine.syncing)
        }
    }

    private func chooseNAS() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Pick a folder on your NAS (connect to it in Finder first with ⌘K if it's not listed)"
        panel.directoryURL = engine.nasTarget?.mountedRoot() ?? URL(fileURLWithPath: "/Volumes")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let t = NASTarget.from(pickedFolder: url) {
            engine.nasTarget = t
            engine.nasEnabled = true
            engine.info("NAS set to \(t.label) (\(t.shareURL.absoluteString))")
        } else {
            engine.warn("\(url.path) isn't on a network share — pick a folder on the NAS.")
        }
    }

    // MARK: Sync

    private var syncSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if engine.syncing {
                    Button(role: .cancel) { engine.cancel() } label: {
                        Label("Cancel", systemImage: "stop.fill").frame(minWidth: 140)
                    }
                    .controlSize(.large)
                } else {
                    Button { engine.sync() } label: {
                        Label(totalNew.0 > 0 ? "Sync \(totalNew.0) new file\(totalNew.0 == 1 ? "" : "s")" : "Sync",
                              systemImage: "arrow.down.circle.fill")
                            .frame(minWidth: 140)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(engine.sources.isEmpty || engine.scanning)
                }
                if engine.scanning && !engine.syncing {
                    ProgressView().controlSize(.small).padding(.leading, 6)
                    Text("Checking what's new…").foregroundStyle(.secondary)
                } else if !engine.syncing && totalNew.0 > 0 {
                    Text(fmtBytes(totalNew.1) + " to download").foregroundStyle(.secondary)
                } else if !engine.syncing && !engine.sources.isEmpty && !engine.stats.isEmpty {
                    Label("Up to date", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Spacer()
            }
            if engine.syncing {
                let p = engine.progress
                ProgressView(value: p.fraction)
                HStack {
                    Text("\(p.phase): \(p.index) of \(p.total) · \(p.currentName)").lineLimit(1)
                    Spacer()
                    Text(speedLine(p)).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
    }

    private func speedLine(_ p: SyncProgress) -> String {
        var s = "\(fmtBytes(p.bytesDone)) / \(fmtBytes(p.bytesTotal))"
        if p.bytesPerSecond > 0 { s += " · \(fmtBytes(Int64(p.bytesPerSecond)))/s" }
        if let eta = p.eta, eta.isFinite {
            let f = DateComponentsFormatter()
            f.allowedUnits = eta > 3600 ? [.hour, .minute] : [.minute, .second]
            f.unitsStyle = .abbreviated
            s += " · \(f.string(from: eta) ?? "") left"
        }
        if p.failed > 0 { s += " · \(p.failed) failed" }
        return s
    }

    // MARK: Log

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { proxy in
                List(engine.log) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Calendar.current.isDateInToday(line.time)
                             ? line.time.formatted(.dateTime.hour().minute().second())
                             : line.time.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(minWidth: 92, alignment: .leading)
                        Text(line.text).font(.callout).foregroundStyle(color(line.level)).textSelection(.enabled)
                    }
                    .id(line.id)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .onChange(of: engine.log.count) {
                    if let last = engine.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onAppear { if let last = engine.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    private func color(_ l: LogLine.Level) -> Color {
        switch l {
        case .info: return .primary
        case .ok: return .green
        case .warn: return .orange
        case .error: return .red
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = engine.destination
        if panel.runModal() == .OK, let url = panel.url { engine.destination = url }
    }
}

struct SourceRow: View {
    let source: PhotoSource
    let stats: SourceStats?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: source.kind == .camera ? "camera.fill" : "sdcard.fill")
                .font(.title2).frame(width: 32)
                .foregroundStyle(source.isReady ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayName).font(.body.weight(.semibold))
                Text(source.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let s = stats {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(s.files) files · \(fmtBytes(s.bytes))").font(.callout)
                    Text(s.newFiles > 0 ? "\(s.newFiles) new · \(fmtBytes(s.newBytes))" : "All synced")
                        .font(.caption).foregroundStyle(s.newFiles > 0 ? .orange : .green)
                }
            } else if !source.isReady {
                ProgressView().controlSize(.small)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}
