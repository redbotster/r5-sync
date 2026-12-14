import SwiftUI
import AppKit

struct R5SyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var engine = SyncEngine()
    @StateObject private var library: LibraryEngine
    @StateObject private var assistant: LibraryAssistant
    @StateObject private var nav = Navigator()
    @AppStorage("menuBar", store: SyncEngine.defaults) private var showMenuBar = true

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
                    Notifier.requestPermission()
                    ClaudeClient.warmUp()
                    Updater.shared.checkIfDue()
                }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1360, height: 880)
        .commands { NavigationCommands(nav: nav, library: library) }

        Settings {
            AISettingsView().environmentObject(library)
        }

        MenuBarExtra(isInserted: $showMenuBar) {
            MenuBarContent().environmentObject(engine).environmentObject(library).environmentObject(nav)
        } label: {
            Image(systemName: engine.syncing ? "arrow.triangle.2.circlepath.camera.fill" : "camera.aperture")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var control: ControlServer?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)   // needed when launched as a bare SwiftPM binary
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationWillTerminate(_ notification: Notification) { Catalog.flush() }
    /// With the menu-bar icon on, closing the window keeps R5 Sync running (auto-sync, the API, backups).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(SyncEngine.defaults.object(forKey: "menuBar") as? Bool ?? true)
    }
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
                        Divider()
                        backupsSection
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
                SourceRow(source: src, stats: engine.stats[src.id], safety: engine.safety[src.id], checking: engine.checkingSafety)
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

    // MARK: Extra backups

    private var backupsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("More backups").font(.headline)
                Spacer()
                Button("Back up now") { Task { await engine.backupNow() } }
                    .disabled(engine.syncing || (engine.nasTarget == nil && engine.extraBackups.isEmpty))
                Menu("Add folder…") {
                    ForEach(ExtraBackup.suggestions().filter { p in !engine.extraBackups.contains { $0.path == p } }, id: \.self) { p in
                        Button(ExtraBackup(path: p).label) { engine.extraBackups.append(ExtraBackup(path: p, mode: .jpegs)) }
                    }
                    Divider()
                    Button("Choose a folder…") { chooseBackupFolder() }
                }
                .fixedSize().disabled(engine.syncing)
            }
            if engine.extraBackups.isEmpty {
                Text("Copy the library to Google Drive for desktop, iCloud Drive, Amazon Photos' folder or an external disk after each sync. Tip: choose “Edits & exports only” for cloud folders so RAW files don't fill them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach($engine.extraBackups) { $b in
                HStack {
                    Toggle("", isOn: $b.enabled).labelsHidden().toggleStyle(.checkbox)
                    Image(systemName: b.path.contains("Google") ? "g.circle.fill" : b.path.contains("Mobile Documents") ? "icloud.fill" : "externaldrive.fill")
                        .foregroundStyle(.secondary)
                    Text(b.label).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Picker("", selection: $b.mode) {
                        Text("Everything").tag(ExtraBackup.Mode.everything)
                        Text("Edits & exports only").tag(ExtraBackup.Mode.jpegs)
                    }.labelsHidden().fixedSize()
                    Button { engine.extraBackups.removeAll { $0.path == b.path } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Stop backing up here (nothing is deleted)")
                }
            }
            Toggle("Verify every backup copy with checksums (slower; catches silent corruption)", isOn: $engine.verifyChecksums)
                .toggleStyle(.checkbox)
        }
    }

    private func chooseBackupFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.message = "Pick a folder to copy your photos into after each sync"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        engine.extraBackups.append(ExtraBackup(path: url.path))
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
    var safety: SafeStatus? = nil
    var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row
            if let s = safety {
                HStack(spacing: 6) {
                    Image(systemName: s.safe ? "checkmark.shield.fill" : s.missingCount > 0 ? "exclamationmark.shield.fill" : "shield.lefthalf.filled")
                        .foregroundStyle(s.safe ? .green : s.missingCount > 0 ? .orange : .yellow)
                    Text(s.headline).font(.callout)
                    if !s.nasChecked && s.missingCount == 0 { Text("(NAS not connected, so not checked)").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    if checking { ProgressView().controlSize(.small) }
                }
                .help(s.safe ? "Every file on this card is on your Mac and on the NAS, matched by name and size. You can format the card in the camera."
                             : s.missing.isEmpty ? "" : "Not copied yet: " + s.missing.joined(separator: ", "))
            }
            if let st = stats, st.duplicates > 0 {
                Text("\(st.duplicates) files are second copies (the camera recorded to both cards); each is imported once.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if source.isReady { CardTools(source: source) }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private var row: some View {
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
    }
}


// MARK: - Menu bar

struct MenuBarContent: View {
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var nav: Navigator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let newFiles = engine.stats.values.reduce(0) { $0 + $1.newFiles }
        let newBytes = engine.stats.values.reduce(Int64(0)) { $0 + $1.newBytes }
        if engine.sources.isEmpty {
            Text("No camera or card connected")
        }
        ForEach(engine.sources, id: \.id) { src in
            let st = engine.stats[src.id]
            Text("\(src.displayName): \(st.map { $0.newFiles > 0 ? "\($0.newFiles) new" : "all imported" } ?? "scanning…")")
            if let s = engine.safety[src.id] { Text((s.safe ? "✓ " : "") + s.headline).font(.caption) }
        }
        Divider()
        if engine.syncing {
            Text("\(engine.progress.phase) \(engine.progress.index) of \(engine.progress.total)…")
            Button("Cancel") { engine.cancel() }
        } else {
            Button(newFiles > 0 ? "Import \(newFiles) new (\(fmtBytes(newBytes)))" : "Nothing new to import") { engine.sync() }
                .disabled(newFiles == 0)
            Button("Back up now") { Task { await engine.backupNow() } }
                .disabled(engine.nasTarget == nil && engine.extraBackups.isEmpty)
        }
        if library.job != nil { JobProgressLine(monitor: library.jobMonitor) }
        Divider()
        Button("Open R5 Sync") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }.keyboardShortcut("o")
        Button("Open Library") { nav.place = .collection(.all); openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Divider()
        Button("Quit R5 Sync") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}


// MARK: - Problem files, byte-for-byte check, format

struct CardTools: View {
    @EnvironmentObject var engine: SyncEngine
    let source: PhotoSource
    @State private var showIssues = false
    @State private var showFormat = false
    @State private var confirm = ""
    @State private var formatMessage: String?
    @State private var formatting = false

    private var issues: [CardIssue] { engine.issues.filter { $0.sourceID == source.id } }
    private var failed: [CardIssue] { issues.filter { $0.kind == .failed } }
    private var check: DeepCheck? { engine.deepChecks[source.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !issues.isEmpty {
                DisclosureGroup(isExpanded: $showIssues) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(issues) { i in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: i.kind == .empty ? "doc.badge.ellipsis" : "xmark.octagon.fill")
                                    .foregroundStyle(i.kind == .empty ? Color.secondary : Color.red)
                                Text(i.name).font(.caption.monospaced())
                                Text(i.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }.padding(.top, 4)
                } label: {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(issueSummary).font(.callout)
                        Spacer()
                        if !failed.isEmpty {
                            Button("Retry \(failed.count) failed") { Task { await engine.retryFailed() } }
                                .disabled(engine.syncing).controlSize(.small)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Image(systemName: check?.clean == true ? "checkmark.seal.fill" : "seal")
                    .foregroundStyle(check?.clean == true ? .green : check?.finished == true ? .orange : .secondary)
                Text(check?.headline ?? "Copies not checked byte-for-byte yet").font(.callout)
                    .foregroundStyle(check == nil ? .secondary : .primary)
                Spacer()
                Button(check == nil ? "Check copies" : "Check again") { Task { await engine.deepCheck(sourceID: source.id) } }
                    .disabled(engine.syncing).controlSize(.small)
                    .help("Reads every copy on the Mac and NAS and compares SHA-256 with the card. Required before formatting.")
                if source.kind == .card {
                    Button("Format card…") { confirm = ""; formatMessage = nil; showFormat = true }
                        .disabled(engine.formatBlocker(sourceID: source.id) != nil).controlSize(.small)
                        .help(engine.formatBlocker(sourceID: source.id) ?? "Erase this card. Every file is verified as copied.")
                }
            }
        }
        .sheet(isPresented: $showFormat) { formatSheet }
    }

    private var issueSummary: String {
        let e = issues.count - failed.count
        var parts: [String] = []
        if !failed.isEmpty { parts.append("\(failed.count) failed to copy") }
        if e > 0 { parts.append("\(e) empty on the card (unrecoverable)") }
        return parts.joined(separator: " · ")
    }

    private var formatSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Erase \(source.displayName)?", systemImage: "exclamationmark.triangle.fill").font(.title3.bold())
            Text("All \(check?.total ?? 0) files were read back from your copies and match the card byte-for-byte. A list of everything on the card is saved to the library's .r5sync/cards folder first.")
            Text("Canon recommends formatting once more in the camera afterwards (Menu › Format card).")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Type \(source.displayName) to confirm", text: $confirm).textFieldStyle(.roundedBorder)
            if let m = formatMessage { Text(m).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel") { showFormat = false }.keyboardShortcut(.cancelAction)
                Button(formatting ? "Erasing…" : "Erase card", role: .destructive) {
                    formatting = true
                    Task {
                        let r = await engine.formatCard(sourceID: source.id, confirmName: confirm)
                        formatting = false; formatMessage = r.message
                        if r.ok { showFormat = false }
                    }
                }
                .disabled(confirm != source.displayName || formatting)
            }
        }
        .padding(20).frame(width: 440)
    }
}
