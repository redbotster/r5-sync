import SwiftUI
import AppKit

struct R5SyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var engine = SyncEngine()
    @StateObject private var library: LibraryEngine
    @StateObject private var assistant: LibraryAssistant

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
                .frame(minWidth: 900, minHeight: 620)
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
        .defaultSize(width: 1280, height: 820)

        Settings {
            AISettingsView().environmentObject(library)
        }
    }
}

struct MainView: View {
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var library: LibraryEngine
    @AppStorage("uiTab", store: SyncEngine.defaults) private var tab = "import"

    var body: some View {
        TabView(selection: $tab) {
            ContentView().padding(.top, 4)
                .tabItem { Label("Import", systemImage: "camera") }.tag("import")
            LibraryView()
                .tabItem { Label("Library", systemImage: "photo.on.rectangle.angled") }.tag("library")
        }
        .overlay(alignment: .bottom) {
            if let m = library.lastMessage, library.job == nil {
                Text(m).font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, 10)
                    .transition(.opacity)
            }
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

struct ContentView: View {
    @EnvironmentObject var engine: SyncEngine

    private var totalNew: (Int, Int64) {
        engine.stats.values.reduce((0, 0)) { ($0.0 + $1.newFiles, $0.1 + $1.newBytes) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            sourcesSection
            destinationSection
            nasSection
            syncSection
            logSection
        }
        .padding(20)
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
            Text("Activity").font(.headline)
            ScrollViewReader { proxy in
                List(engine.log) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(line.time, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(line.text).font(.callout).foregroundStyle(color(line.level)).textSelection(.enabled)
                    }
                    .id(line.id)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .onChange(of: engine.log.count) {
                    if let last = engine.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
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
