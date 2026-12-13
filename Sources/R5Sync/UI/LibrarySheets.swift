import SwiftUI
import AppKit

// MARK: - Viewer

struct PhotoViewer: View {
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var nav: Navigator
    let rels: [String]
    @State var current: String
    @State private var showing: String?        // nil = original preview, else an edit's rel path
    @State private var recipe: EditRecipe?
    @State private var rendering = false
    @State private var showEdit = false
    @State private var showEnhance = false
    @StateObject private var zoom = ZoomState()
    @StateObject private var zoomBefore = ZoomState()
    @State private var link = ZoomLink()
    @State private var peek = false            // holding \ shows the original
    @State private var split = false           // Y: before | after

    init(rels: [String], current: String) {
        self.rels = rels
        _current = State(initialValue: current)
    }

    private var record: PhotoRecord? { _ = library.revision; return library.catalog[current] }
    private var index: Int { rels.firstIndex(of: current) ?? 0 }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if record?.isVideo == true {
                        VideoClipView(url: library.originalURL(current), rel: current)
                    } else if let showing {
                        let u = library.root.appendingPathComponent(showing)
                        let before = ZoomableImage(previewURL: library.previewURL(current), fullURL: library.originalURL(current),
                                                   state: zoomBefore, link: link)
                        let after = ZoomableImage(previewURL: u, fullURL: u, state: zoom, link: link)
                        if split {
                            HStack(spacing: 2) {
                                before.overlay(alignment: .topLeading) { tag("Before") }
                                after.overlay(alignment: .topLeading) { tag("After") }
                            }
                        } else {
                            ZStack {
                                before.opacity(peek ? 1 : 0)
                                after.opacity(peek ? 0 : 1)
                            }
                            .overlay(alignment: .topLeading) { tag(peek ? "Before (original)" : "After — hold \\ for before, Y for side by side") }
                        }
                    } else {
                        ZoomableImage(previewURL: library.previewURL(current), fullURL: library.originalURL(current), state: zoom)
                    }
                }
                .overlay(alignment: .bottomTrailing) { if record?.isVideo != true { ZoomControls(state: zoom) } }
                .overlay(alignment: .top) { reviewBadge }
                filmstrip
            }
            .frame(minWidth: 600)
            sidePanel.frame(minWidth: 280, idealWidth: 320, maxWidth: 380)
        }
        .focusable().focused($focused).focusEffectDisabled()
        .onAppear { focused = true; installKeys() }
        .onDisappear { if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil } }
        .onChange(of: current) { nav.selection = [current]; nav.viewer = current }
        .onChange(of: zoom.isFit) { if !zoom.isFit { prefetchFullNeighbours() } }
        .onReceive(NotificationCenter.default.publisher(for: .r5ViewerCommand)) { n in
            switch n.object as? String ?? "" {
            case "zoom:actual": zoom.actualPixels()
            case "zoom:fit": zoom.fit()
            case "zoom:in": zoom.zoomIn()
            case "zoom:out": zoom.zoomOut()
            case let c where c.hasPrefix("step:"): step(Int(c.dropFirst(5)) ?? 1)
            case "sheet:enhance": showEnhance = true
            case "sheet:edit": showEdit = true
            case "sheet:none": showEnhance = false; showEdit = false
            default: break
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .principal) {
                Button { step(-1) } label: { Image(systemName: "chevron.backward.circle") }.disabled(index == 0).help("Previous (←)")
                Text("\(index + 1) of \(rels.count)").monospacedDigit().foregroundStyle(.secondary)
                Button { step(1) } label: { Image(systemName: "chevron.forward.circle") }.disabled(index >= rels.count - 1).help("Next (→)")
                Button { nav.viewer = nil } label: { Label("Grid", systemImage: "square.grid.2x2") }.help("Back to the grid (Esc)")
            }
        }
        .task(id: current) {
            let root = library.root, rel = current
            if !FileManager.default.fileExists(atPath: library.previewURL(rel).path) {
                await Task.detached(priority: .userInitiated) { try? ThumbnailCache.build(root: root, rel: rel) }.value
            }
            prefetchNeighbours()
            // Open edited photos on their newest edit, so before/after is one key away.
            showing = library.catalog[current]?.edits.last(where: { !Catalog.isVideo($0) })
            recipe = showing.flatMap(loadRecipe)
            peek = false
        }
        .sheet(isPresented: $showEdit) { AIEditSheet(targets: [current]) }
        .sheet(isPresented: $showEnhance) { EnhanceSheet(targets: [current]) }
    }

    private func tag(_ t: String) -> some View {
        Text(t).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.6), in: Capsule()).padding(10)
    }

    /// Decodes the next two and previous one ahead of time, so arrow keys flip instantly.
    private func prefetchNeighbours() {
        let i = index
        let near = [i + 1, i + 2, i - 1, i + 3].filter { rels.indices.contains($0) }.map { rels[$0] }.filter { !Catalog.isVideo($0) }
        let root = library.root
        let urls = near.map { library.previewURL($0) }
        Task.detached(priority: .utility) {
            for (rel, u) in zip(near, urls) where !FileManager.default.fileExists(atPath: u.path) {
                try? ThumbnailCache.build(root: root, rel: rel)
            }
            PreviewCache.shared.prefetch(urls)
        }
        if !zoom.isFit { prefetchFullNeighbours() }
    }

    /// While you're zoomed in (checking focus), the next photo's full-size image is decoded in the background.
    private func prefetchFullNeighbours() {
        let i = index
        let next = [i + 1, i - 1].filter { rels.indices.contains($0) }.map { rels[$0] }.filter { !Catalog.isVideo($0) }
        FullImageCache.shared.prefetch(next.map { library.originalURL($0) })
    }

    private func step(_ d: Int) {
        let i = index + d
        if rels.indices.contains(i) { current = rels[i] }
        else if d > 0, nav.reviewList != nil { library.say("Review done — every photo in this set has a decision"); nav.viewer = nil }
    }

    @ViewBuilder private var reviewBadge: some View {
        if nav.reviewList != nil {
            let t = library.tasteProgress
            HStack(spacing: 10) {
                Text("Review \(index + 1) of \(rels.count)").bold()
                Text("P pick · X hide · 1–5 stars · ← back")
                if t.picks < t.needed || t.hides < t.needed {
                    Text("Learning your taste: \(min(t.picks, t.needed))/\(t.needed) picks, \(min(t.hides, t.needed))/\(t.needed) hides")
                        .foregroundStyle(.yellow)
                } else { Label("Curation uses your taste", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            .font(.caption).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6).background(.black.opacity(0.65), in: Capsule()).padding(.top, 10)
        }
    }

    @FocusState private var focused: Bool
    @State private var keyMonitor: Any?

    /// Viewer shortcuts work no matter which view has focus (the zoomable image would otherwise eat the arrows),
    /// except while typing in a text field.
    private func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { e in
            if NSApp.keyWindow?.firstResponder is NSText { return e }       // typing (search, prompts)
            if NSApp.keyWindow?.attachedSheet != nil { return e }           // a sheet is open
            if e.modifierFlags.contains(.command) { return e }              // leave menu shortcuts alone
            if e.charactersIgnoringModifiers == "\\" {                       // hold \ = before
                peek = e.type == .keyDown && showing != nil
                return nil
            }
            if e.type == .keyUp { return e }
            switch e.keyCode {
            case 123, 126: step(-1); return nil                             // ← ↑
            case 124, 125: step(1); return nil                              // → ↓
            case 53: nav.viewer = nil; return nil                           // Esc
            case 49: nav.viewer = nil; return nil                           // Space toggles back to grid
            default: break
            }
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "p": library.setFlag(.pick, for: [current]); step(1)
            case "x": library.setFlag(.hidden, for: [current]); step(1)
            case "u": library.setFlag(.none, for: [current])
            case "0": library.setRating(nil, for: [current])
            case let c? where ["1", "2", "3", "4", "5"].contains(c):
                library.setRating(Int(c), for: [current]); if nav.reviewList != nil { step(1) }
            case "y": if showing != nil { split.toggle() } else { library.say("Pick an edited version to compare before / after") }
            case "+", "=": zoom.zoomIn()
            case "-", "_": zoom.zoomOut()
            case "f": zoom.fit()
            case "z": zoom.toggle()
            case "e": showEdit = true
            case "h": showEnhance = true
            default: return e
            }
            return nil
        }
    }

    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 4) {
                    ForEach(rels, id: \.self) { r in
                        AsyncImageView(url: library.thumbURL(r), contentMode: .fill)
                            .frame(width: 72, height: 54).clipped()
                            .overlay(Rectangle().stroke(r == current ? Color.accentColor : .clear, lineWidth: 2))
                            .onTapGesture { current = r }
                            .id(r)
                    }
                }.padding(6)
            }
            .frame(height: 68).background(.black.opacity(0.85))
            .onChange(of: current) { proxy.scrollTo(current, anchor: .center) }
            .onAppear { proxy.scrollTo(current, anchor: .center) }
        }
    }

    @ViewBuilder
    private var sidePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(record?.name ?? current).font(.headline)
                    Spacer()
                    Text("\(index + 1) / \(rels.count)").foregroundStyle(.secondary).monospacedDigit()
                }
                if let r = record {
                    if let d = r.captureDate { Text(d.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary) }
                    if let e = r.exposureSummary { Text(e).font(.callout) }
                    if let l = r.lens { Text(l).font(.caption).foregroundStyle(.secondary) }

                    StarsView(rating: r.rating ?? 0, size: .title3) { library.setRating($0, for: [current]) }
                    HStack {
                        flagButton("Pick", "star.fill", .pick, r)
                        flagButton("Hide", "eye.slash", .hidden, r)
                        flagButton("Auto", "arrow.uturn.backward", .none, r)
                    }
                    GroupBox("Curation") {
                        VStack(alignment: .leading, spacing: 4) {
                            if let a = r.auto { Label(a.label, systemImage: a.hides ? "eye.slash" : (r.isBest ? "crown" : "checkmark.circle")) }
                            if let s = r.score { Text("Score \(Int(s)) / 100").font(.callout) }
                            if let n = r.ai?.note, !n.isEmpty { Text("Claude: \(n)").font(.callout).italic() }
                            if let c = r.caption { Text(c).font(.callout) }
                            if let t = r.analysis?.tags, !t.isEmpty { Text(t.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GroupBox("Versions") {
                        VStack(alignment: .leading, spacing: 6) {
                            versionRow("Original", nil)
                            ForEach(r.edits, id: \.self) { e in versionRow(URL(fileURLWithPath: e).lastPathComponent, e) }
                            Button { showEdit = true } label: { Label("New AI edit…", systemImage: "wand.and.stars") }
                                .disabled(library.busy)
                            Button { showEnhance = true } label: { Label("Enhance (restore)…", systemImage: "sparkles.rectangle.stack") }
                                .disabled(library.busy)
                                .help("Final restoration pass: noise cleanup, sharpening, face repair (H)")
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if showing != nil, recipe != nil { recipeEditor }
                    HStack {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([showing.map { library.root.appendingPathComponent($0) } ?? library.originalURL(current)])
                        }
                        OpenWithMenu(url: showing.map { library.root.appendingPathComponent($0) } ?? library.originalURL(current))
                            .fixedSize()
                    }
                }
                Button("Keyboard shortcuts  ⌘/") { nav.showShortcuts = true }.buttonStyle(.link).font(.caption)
            }
            .padding(14)
        }
    }

    private func flagButton(_ title: String, _ icon: String, _ flag: UserFlag, _ r: PhotoRecord) -> some View {
        Button { library.setFlag(flag, for: [current]) } label: { Label(title, systemImage: icon) }
            .buttonStyle(.bordered).tint(r.flag == flag && flag != .none ? .accentColor : nil)
    }

    private func versionRow(_ title: String, _ rel: String?) -> some View {
        Button {
            showing = rel
            recipe = rel.flatMap(loadRecipe)
        } label: {
            HStack {
                Image(systemName: rel == nil ? "photo" : "wand.and.stars")
                Text(title).lineLimit(1)
                Spacer()
                if showing == rel { Image(systemName: "checkmark") }
            }
        }.buttonStyle(.plain)
    }

    private func loadRecipe(_ rel: String) -> EditRecipe? {
        let url = library.root.appendingPathComponent(rel).deletingPathExtension().appendingPathExtension("json")
        guard let d = try? Data(contentsOf: url),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              o["kind"] as? String != "enhance",   // re-rendering would drop the restoration
              let r = o["recipe"], let rd = try? JSONSerialization.data(withJSONObject: r) else { return nil }
        return try? JSONDecoder().decode(EditRecipe.self, from: rd)
    }

    private var recipeEditor: some View {
        GroupBox("Adjust this edit") {
            VStack(alignment: .leading, spacing: 4) {
                slider("Exposure", \.exposure, -3...3, 0.05)
                slider("Temperature", \.temperature, -3000...3000, 50)
                slider("Tint", \.tint, -100...100, 1)
                slider("Contrast", \.contrast, -100...100, 1)
                slider("Highlights", \.highlights, -100...100, 1)
                slider("Shadows", \.shadows, -100...100, 1)
                slider("Whites", \.whites, -100...100, 1)
                slider("Blacks", \.blacks, -100...100, 1)
                slider("Vibrance", \.vibrance, -100...100, 1)
                slider("Saturation", \.saturation, -100...100, 1)
                slider("Clarity", \.clarity, 0...100, 1)
                slider("Noise reduction", \.noiseReduction, 0...100, 1)
                slider("Vignette", \.vignette, 0...100, 1)
                slider("Sharpening", \.sharpening, 0...100, 1)
                Text("Subject and background").font(.caption.weight(.semibold)).padding(.top, 4)
                slider("Subject exp.", \.subjectExposure, -2...2, 0.05)
                slider("Backgr. exp.", \.backgroundExposure, -2...2, 0.05)
                slider("Backgr. sat.", \.backgroundSaturation, -100...100, 1)
                slider("Backgr. noise", \.backgroundNoiseReduction, 0...100, 1)
                slider("Backgr. blur", \.backgroundBlur, 0...100, 1)
                slider("Skin smoothing", \.skinSmoothing, 0...100, 1)
                HStack {
                    slider("Straighten", \.straighten, -15...15, 0.1)
                    Button("Level") {
                        if let a = Develop.levelAngle(library.previewURL(current)) { recipe?.straighten = a }
                        else { library.say("No clear horizon found") }
                    }.controlSize(.small).help("Detect the horizon and level it")
                }
                HStack {
                    Button("Copy settings") { library.copiedRecipe = recipe; library.say("Edit settings copied. Select photos and press ⇧⌘V.") }
                        .help("Copy these settings to paste onto other photos (⇧⌘C)")
                    Spacer()
                    if rendering { ProgressView().controlSize(.small) }
                    Button("Render as new copy") { renderRecipe() }.disabled(rendering)
                }
                Text("Edits are never overwritten; each render is a new file.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func slider(_ name: String, _ kp: WritableKeyPath<EditRecipe, Double>, _ range: ClosedRange<Double>, _ step: Double) -> some View {
        let binding = Binding<Double>(get: { recipe?[keyPath: kp] ?? 0 }, set: { recipe?[keyPath: kp] = $0 })
        return HStack {
            Text(name).font(.caption).frame(width: 96, alignment: .leading)
            Slider(value: binding, in: range, step: step)
            Text(String(format: step < 1 ? "%.2f" : "%.0f", binding.wrappedValue)).font(.caption.monospacedDigit()).frame(width: 44, alignment: .trailing)
        }
    }

    private func renderRecipe() {
        guard let recipe, let source = showing else { return }
        rendering = true
        Task {
            defer { rendering = false }
            if let out = try? await library.rerender(original: current, recipe: recipe) {
                // copy the sidecar so the new version can be adjusted again
                let src = library.root.appendingPathComponent(source).deletingPathExtension().appendingPathExtension("json")
                if let d = try? Data(contentsOf: src), var o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    o["recipe"] = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe))) ?? [:]
                    o["refined_from"] = source
                    let dst = library.root.appendingPathComponent(out).deletingPathExtension().appendingPathExtension("json")
                    try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]).write(to: dst)
                }
                showing = out
            }
        }
    }
}

// MARK: - AI edit

struct AIEditSheet: View {
    @EnvironmentObject var library: LibraryEngine
    @Environment(\.dismiss) private var dismiss
    let targets: [String]
    @State private var instruction = ""
    @State private var preset = ""
    @State private var reference = ""
    @State private var consistent = true
    @State private var fullRes = true
    @State private var format: OutputFormat = .jpeg
    @State private var savePresetName = ""
    @State private var economy = false
    @State private var sampleFirst = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("AI edit \(targets.count) photo\(targets.count == 1 ? "" : "s")").font(.title2.bold())
            Text("Claude looks at each photo and sets the develop sliders; R5 Sync renders a new copy from the RAW into an Edits folder. Originals are never touched.")
                .font(.callout).foregroundStyle(.secondary)
            Picker("Style preset", selection: $preset) {
                Text("None").tag("")
                ForEach(AISettings.allPresets) { p in Text(p.name).tag(p.name) }
            }
            if let p = AISettings.preset(named: preset) { Text(p.instruction).font(.caption).foregroundStyle(.secondary) }
            Text("Instructions (optional with a preset)").font(.headline)
            TextEditor(text: $instruction).font(.body).frame(height: 80)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                TextField("Match the look of… (photo path, optional)", text: $reference)
                if targets.count == 1 { Button("Use this photo") { reference = targets[0] } }
            }
            if targets.count > 1 { Toggle("Keep a consistent look across the batch", isOn: $consistent) }
            Toggle("Economy: half price, results in minutes to an hour (Message Batches)", isOn: $economy)
                .help("Sends all photos as one batch. Good for big sets you don't need right away.")
            if targets.count > 4 {
                Toggle("Edit 3 samples first, then approve the rest", isOn: $sampleFirst)
                    .help("Claude edits 3 photos spread across the set right away. Check them, then approve the others (at batch price if Economy is on).")
            }
            HStack {
                Toggle("Full resolution", isOn: $fullRes)
                Picker("Format", selection: $format) { Text("JPEG").tag(OutputFormat.jpeg); Text("HEIC").tag(OutputFormat.heic) }.frame(width: 180)
            }
            HStack {
                TextField("Save as preset named…", text: $savePresetName).frame(width: 220)
                Button("Save preset") {
                    AISettings.savePreset(.init(name: savePresetName, instruction: instruction, referencePath: reference.isEmpty ? nil : reference))
                    preset = savePresetName; savePresetName = ""
                }.disabled(savePresetName.isEmpty || instruction.isEmpty)
            }
            Divider()
            HStack {
                if !ClaudeClient.isConfigured {
                    Label("Add a Claude API key in Settings (⌘,)", systemImage: "key").foregroundStyle(.orange)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "≈ $%.2f with %@", library.aiEditEstimate(count: targets.count, economy: economy), ClaudeClient.model))
                        Text(String(format: "This month: $%.2f%@", Spend.thisMonth,
                                    Spend.monthlyLimit > 0 ? String(format: " of $%.0f limit", Spend.monthlyLimit) : ""))
                            .font(.caption)
                    }.foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Edit \(targets.count) photo\(targets.count == 1 ? "" : "s")") {
                    var o = AIEditOptions()
                    o.instruction = instruction
                    o.preset = preset.isEmpty ? nil : preset
                    o.referencePath = reference.isEmpty ? nil : reference
                    o.consistentLook = consistent
                    o.maxPixel = fullRes ? nil : 2048
                    o.format = format
                    o.economy = economy
                    let t = targets, sample = sampleFirst && targets.count > 4
                    Task { if sample { await library.aiEditWithSample(rels: t, options: o) } else { await library.aiEdit(rels: t, options: o) } }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!ClaudeClient.isConfigured || (instruction.isEmpty && preset.isEmpty && reference.isEmpty))
            }
        }
        .padding(20).frame(width: 560)
    }
}

// MARK: - Export

struct ExportSheet: View {
    @EnvironmentObject var library: LibraryEngine
    @Environment(\.dismiss) private var dismiss
    let targets: [String]
    @State private var size = 2048
    @State private var format: OutputFormat = .jpeg
    @State private var quality = 0.85
    @State private var fromRAW = false
    @State private var useEdits = true
    @State private var destination: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export \(targets.count) photo\(targets.count == 1 ? "" : "s")").font(.title2.bold())
            Text("Smaller copies go into an Exports/\(size == 0 ? "full" : "\(size)px") folder inside each shoot folder.")
                .font(.callout).foregroundStyle(.secondary)
            Picker("Size (long edge)", selection: $size) {
                Text("1080 px (Instagram)").tag(1080)
                Text("2048 px (web / sharing)").tag(2048)
                Text("3840 px (4K screens)").tag(3840)
                Text("Full size").tag(0)
            }
            Picker("Format", selection: $format) { Text("JPEG").tag(OutputFormat.jpeg); Text("HEIC (smaller)").tag(OutputFormat.heic) }
            HStack { Text("Quality"); Slider(value: $quality, in: 0.5...1); Text("\(Int(quality * 100))").monospacedDigit() }
            Toggle("Use the edited version when a photo has one", isOn: $useEdits)
            Toggle("Render from RAW (slower, best quality; otherwise uses the camera's JPEG)", isOn: $fromRAW)
            HStack {
                Text("Save to:")
                Text(destination?.path ?? "Exports folder inside each shoot").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Choose…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                    if p.runModal() == .OK { destination = p.url }
                }
                if destination != nil { Button("Reset") { destination = nil } }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export") {
                    let o = ExportOptions(maxPixel: size == 0 ? nil : size, format: format, quality: quality, fromRAW: fromRAW,
                                          destination: destination?.path, useEdits: useEdits)
                    let t = targets
                    Task { await library.export(rels: t, options: o) }
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480)
    }
}

// MARK: - Assistant

struct AssistantPanel: View {
    @EnvironmentObject var assistant: LibraryAssistant
    @State private var prompt = ""

    private let examples = [
        "Hide every shot where the main skater's eyes are closed",
        "Pick the 10 best photos of the whole show and export them at 2048 px",
        "Give my picks a warm film look and save it as a preset",
        "Which solo performances have no sharp photo yet?",
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Ask Claude", systemImage: "sparkles").font(.headline)
                Spacer()
                if assistant.costUSD > 0 { Text(String(format: "$%.2f", assistant.costUSD)).font(.caption).foregroundStyle(.secondary) }
                Button { assistant.reset() } label: { Image(systemName: "trash") }.buttonStyle(.borderless).help("New conversation")
                    .disabled(assistant.running)
            }.padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if assistant.transcript.isEmpty {
                            Text("Tell Claude what to do with your photos. It can search, look at them, flag, AI-edit into new copies, export and caption.")
                                .font(.callout).foregroundStyle(.secondary)
                            ForEach(examples, id: \.self) { e in
                                Button { prompt = e } label: { Text(e).multilineTextAlignment(.leading) }
                                    .buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                        ForEach(assistant.transcript) { e in entry(e).id(e.id) }
                        if assistant.running { ProgressView().controlSize(.small).id("spinner") }
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: assistant.transcript.count) { withAnimation { proxy.scrollTo(assistant.transcript.last?.id, anchor: .bottom) } }
            }
            Divider()
            HStack(alignment: .bottom) {
                TextField("e.g. pick the best 5 of each routine", text: $prompt, axis: .vertical)
                    .lineLimit(1...5).textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                if assistant.running {
                    Button("Stop") { assistant.stop() }
                } else {
                    Button("Send", action: send).disabled(prompt.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }.padding(10)
        }
    }

    private func send() {
        let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !assistant.running else { return }
        prompt = ""
        Task { await assistant.ask(p) }
    }

    @ViewBuilder
    private func entry(_ e: LibraryAssistant.Entry) -> some View {
        switch e.kind {
        case .user:
            Text(e.text).padding(8).background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            Text((try? AttributedString(markdown: e.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(e.text))
                .textSelection(.enabled)
        case .tool:
            Label(e.text, systemImage: "gearshape").font(.caption).foregroundStyle(.secondary).lineLimit(2)
        case .error:
            Label(e.text, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        }
    }
}

// MARK: - Settings

struct AISettingsView: View {
    @EnvironmentObject var library: LibraryEngine
    @State private var key = ""
    @State private var keyStatus = ""
    @State private var model = ClaudeClient.model
    @State private var houseStyle = AISettings.houseStyle
    @State private var editPrompt = AISettings.prompt("edit", default: LibraryEngine.editSystem)
    @State private var curatePrompt = AISettings.prompt("curate", default: LibraryEngine.curateSystem)
    @State private var assistantPrompt = AISettings.prompt("assistant", default: LibraryAssistant.defaultSystem)
    @State private var presets = AISettings.customPresets
    @State private var smallModel = ClaudeClient.smallModel
    @State private var limit = Spend.monthlyLimit

    var body: some View {
        TabView {
            Form {
                Section("Claude API") {
                    SecureField("API key (stored in your Keychain)", text: $key)
                    HStack {
                        Button("Save key") {
                            keyStatus = ClaudeClient.Keychain.write(key.isEmpty ? nil : key) ? "Saved." : "Couldn't save to Keychain."
                            key = ""
                        }
                        Text(ClaudeClient.isConfigured ? "✓ Claude is configured" : "Not configured").foregroundStyle(ClaudeClient.isConfigured ? .green : .orange)
                        Text(keyStatus).foregroundStyle(.secondary)
                    }
                    Text("Get a key at console.anthropic.com → API keys. ANTHROPIC_API_KEY or `ant auth login` also work.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Model", selection: $model) {
                        ForEach(ClaudeClient.models, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .onChange(of: model) { SyncEngine.defaults.set(model, forKey: "aiModel") }
                    Picker("Captions & scene names", selection: $smallModel) {
                        ForEach(ClaudeClient.models, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .onChange(of: smallModel) { SyncEngine.defaults.set(smallModel, forKey: "aiSmallModel") }
                }
                EnhanceSettingsSection()
                Section("Spending") {
                    LabeledContent("This month", value: String(format: "$%.2f", Spend.thisMonth))
                    let months = Spend.ledger.sorted { $0.key > $1.key }.prefix(6)
                    ForEach(Array(months), id: \.key) { month, features in
                        LabeledContent(month) {
                            Text(features.sorted { $0.value > $1.value }
                                    .map { String(format: "%@ $%.2f", $0.key, $0.value) }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text("Monthly limit")
                        TextField("none", value: $limit, format: .currency(code: "USD")).frame(width: 100)
                            .onSubmit { Spend.monthlyLimit = limit }
                        Button("Set") { Spend.monthlyLimit = limit }
                        Text("0 = no limit. AI actions stop when it's reached.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("App") {
                    Toggle("Show R5 Sync in the menu bar (keeps running when the window is closed)",
                           isOn: Binding(get: { SyncEngine.defaults.object(forKey: "menuBar") as? Bool ?? true },
                                         set: { SyncEngine.defaults.set($0, forKey: "menuBar") }))
                    Toggle("Notify me when imports, backups and long jobs finish",
                           isOn: Binding(get: { Notifier.enabled }, set: { Notifier.enabled = $0 }))
                }
                Section("Updates") { UpdateRow() }
                Section("After every sync") {
                    Toggle("Build thumbnails", isOn: $library.autoThumbnails)
                    Toggle("Curate on this Mac (hide blurry, pick best; free)", isOn: $library.autoCurate)
                    Toggle("Also curate with Claude (costs money)", isOn: $library.autoAICurate).disabled(!ClaudeClient.isConfigured)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }

            GooglePhotosSettings()
                .tabItem { Label("Sharing", systemImage: "square.and.arrow.up.on.square") }

            Form {
                Section("Your style (added to every AI request)") {
                    TextEditor(text: $houseStyle).frame(height: 70)
                    Text("e.g. “I shoot youth figure skating. Keep skin natural under colored stage light; never crop off skates.”")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Custom presets") {
                    if presets.isEmpty { Text("Save presets from the AI Edit sheet or ask Claude to save one.").foregroundStyle(.secondary) }
                    ForEach(presets) { p in
                        HStack {
                            VStack(alignment: .leading) { Text(p.name).bold(); Text(p.instruction).font(.caption).lineLimit(2) }
                            Spacer()
                            Button(role: .destructive) { AISettings.deletePreset(p.name); presets = AISettings.customPresets } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                        }
                    }
                }
                Section("Prompts (advanced)") {
                    promptEditor("Editing", $editPrompt)
                    promptEditor("Curation", $curatePrompt)
                    promptEditor("Assistant", $assistantPrompt)
                    Button("Reset prompts to defaults") {
                        for k in ["edit", "curate", "assistant"] { AISettings.setPrompt(k, nil) }
                        editPrompt = LibraryEngine.editSystem; curatePrompt = LibraryEngine.curateSystem
                        assistantPrompt = LibraryAssistant.defaultSystem
                    }
                }
                HStack { Spacer(); Button("Save") { save() }.keyboardShortcut("s") }
            }
            .formStyle(.grouped)
            .tabItem { Label("AI behavior", systemImage: "sparkles") }
        }
        .frame(width: 620, height: 560)
        .onAppear { presets = AISettings.customPresets }
    }

    private func promptEditor(_ title: String, _ text: Binding<String>) -> some View {
        DisclosureGroup(title) { TextEditor(text: text).font(.system(.caption, design: .monospaced)).frame(height: 150) }
    }

    private func save() {
        AISettings.houseStyle = houseStyle
        AISettings.setPrompt("edit", editPrompt == LibraryEngine.editSystem ? nil : editPrompt)
        AISettings.setPrompt("curate", curatePrompt == LibraryEngine.curateSystem ? nil : curatePrompt)
        AISettings.setPrompt("assistant", assistantPrompt == LibraryAssistant.defaultSystem ? nil : assistantPrompt)
    }
}


// MARK: - Video

import AVKit

/// Plays a clip with the system controls; "Trim…" saves a trimmed copy (lossless, no re-encode) into Edits/.
struct VideoClipView: NSViewRepresentable {
    let url: URL
    let rel: String
    @EnvironmentObject var library: LibraryEngine

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let pv = AVPlayerView()
        pv.controlsStyle = .floating
        pv.showsSharingServiceButton = false
        pv.player = AVPlayer(url: url)
        pv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(pv)
        let trim = NSButton(title: "Trim…", target: context.coordinator, action: #selector(Coordinator.trim))
        trim.bezelStyle = .rounded
        trim.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(trim)
        NSLayoutConstraint.activate([
            pv.leadingAnchor.constraint(equalTo: container.leadingAnchor), pv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pv.topAnchor.constraint(equalTo: container.topAnchor), pv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            trim.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            trim.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
        ])
        context.coordinator.playerView = pv
        return container
    }

    func updateNSView(_ v: NSView, context: Context) {
        context.coordinator.parent = self
        if let pv = context.coordinator.playerView, (pv.player?.currentItem?.asset as? AVURLAsset)?.url != url {
            pv.player = AVPlayer(url: url)
        }
    }

    static func dismantleNSView(_ v: NSView, coordinator: Coordinator) { coordinator.playerView?.player?.pause() }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor final class Coordinator: NSObject {
        var parent: VideoClipView
        weak var playerView: AVPlayerView?
        init(parent: VideoClipView) { self.parent = parent }

        @objc func trim() {
            guard let pv = playerView, pv.canBeginTrimming else { return }
            pv.beginTrimming { [weak self] result in
                guard result == .okButton, let self, let item = pv.player?.currentItem else { return }
                let start = item.reversePlaybackEndTime.isValid ? item.reversePlaybackEndTime : .zero
                let end = item.forwardPlaybackEndTime.isValid ? item.forwardPlaybackEndTime : item.duration
                Task { @MainActor in await self.parent.library.trimVideo(rel: self.parent.rel, start: start, end: end) }
            }
        }
    }
}


struct GooglePhotosSettings: View {
    @ObservedObject private var g = GooglePhotos.shared
    @State private var clientID = GooglePhotos.shared.clientID
    @State private var secret = GooglePhotos.shared.clientSecret
    @State private var error: String?
    @State private var working = false

    var body: some View {
        Form {
            Section("Google Photos") {
                Text("R5 Sync can upload picks and edits to Google Photos albums. Google requires your own (free) OAuth client:")
                    .font(.callout)
                VStack(alignment: .leading, spacing: 3) {
                    Text("1. In console.cloud.google.com, create a project and enable the **Photos Library API**.")
                    Text("2. OAuth consent screen: External, add yourself as a test user.")
                    Text("3. Credentials → Create credentials → OAuth client ID → **Desktop app**.")
                    Text("4. Paste the client ID and secret below, then Sign in.")
                }.font(.caption).foregroundStyle(.secondary)
                TextField("Client ID", text: $clientID)
                SecureField("Client secret", text: $secret)
                HStack {
                    if g.signedIn {
                        Label("Signed in", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Spacer()
                        Button("Sign out") { g.signOut() }
                    } else {
                        Spacer()
                        Button(working ? "Waiting for browser…" : "Sign in with Google") {
                            g.clientID = clientID; g.clientSecret = secret; error = nil; working = true
                            Task {
                                do { try await g.signIn() } catch { self.error = error.localizedDescription }
                                working = false
                            }
                        }.disabled(clientID.isEmpty || working)
                    }
                }
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
                Text("Google only lets this app add photos and manage albums it created; it can't see the rest of your library. The sign-in is stored in your Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Other services") {
                Text("Google Drive, iCloud Drive, Dropbox and OneDrive: install their Mac app, then add their folder under Import → More backups (choose “Edits & exports only” to keep RAW files out of paid storage).")
                    .font(.caption)
                Text("Amazon Photos (unlimited full-res photos with Prime): install Amazon Photos for Mac and point its backup at ~/Pictures/R5, or add its upload folder as a backup.")
                    .font(.caption)
                Text("Cheapest offsite copy of the RAWs: Synology Hyper Backup → Backblaze B2 (~$6/TB/month). See the README.")
                    .font(.caption)
            }.foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}


struct UpdateRow: View {
    @ObservedObject private var updater = Updater.shared
    var body: some View {
        Toggle("Check GitHub for new versions once a day", isOn: Binding(get: { updater.autoCheck }, set: { updater.autoCheck = $0 }))
        HStack {
            if updater.updateAvailable, let l = updater.latest {
                Label("Version \(l.version) is available (you have \(Updater.currentVersion))", systemImage: "arrow.down.circle.fill")
                Spacer()
                Button("Release notes") { NSWorkspace.shared.open(l.page) }
                Button("Download") { updater.openDownload() }.buttonStyle(.borderedProminent)
            } else {
                Text(updater.latest == nil ? "Version \(Updater.currentVersion)" : "Up to date (\(Updater.currentVersion))").foregroundStyle(.secondary)
                if let e = updater.lastError { Text(e).font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button(updater.checking ? "Checking…" : "Check now") { Task { await updater.check() } }.disabled(updater.checking)
            }
        }
    }
}
