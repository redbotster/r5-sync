import SwiftUI

/// "Try 3 Looks": Claude proposes three different grades for one photo; keep one, optionally as a free preset.
struct LooksSheet: View {
    @EnvironmentObject var library: LibraryEngine
    @Environment(\.dismiss) private var dismiss
    let rel: String
    @State private var hint = ""
    @State private var looks: [LookVariant] = []
    @State private var loading = false
    @State private var chosen: Int?
    @State private var presetName = ""
    @State private var saved: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Try 3 looks").font(.title2.bold())
            Text("Claude proposes three different edits of \((rel as NSString).lastPathComponent) in one request (≈ $0.05). Keep the one you like as a full-size copy, and save it as a preset to apply to other photos for free.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                TextField("Direction (optional): e.g. warmer, more dramatic, black & white…", text: $hint)
                Button(looks.isEmpty ? "Make looks" : "Try again") { Task { await run() } }
                    .disabled(loading || library.busy).keyboardShortcut(looks.isEmpty ? .defaultAction : nil)
            }
            if loading {
                HStack { ProgressView().controlSize(.small); Text(library.job?.current.isEmpty == false ? library.job!.current : "Claude is looking at the photo…") }
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else if looks.isEmpty {
                AsyncImageView(url: library.previewURL(rel), contentMode: .fit).frame(maxWidth: .infinity, minHeight: 220, maxHeight: 260)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Array(looks.enumerated()), id: \.element.id) { i, v in
                        VStack(alignment: .leading, spacing: 4) {
                            AsyncImageView(url: v.preview, contentMode: .fit)
                                .frame(height: 190)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(chosen == i ? Color.accentColor : .clear, lineWidth: 3))
                                .onTapGesture { chosen = i; presetName = v.name }
                            Text("\(i + 1). \(v.name)").font(.headline)
                            Text(v.summary).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            if let saved { Label(saved, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout) }
            Divider()
            HStack {
                if chosen != nil { TextField("Save as preset (optional)", text: $presetName).frame(width: 220) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Keep this look") {
                    guard let i = chosen else { return }
                    let v = looks[i], name = presetName
                    Task {
                        let out = await library.adoptVariant(v, for: rel, presetName: name)
                        saved = out.map { "Saved \($0)" + (name.isEmpty ? "" : " · preset “\(name)”") } ?? "Couldn't render it"
                    }
                }
                .disabled(chosen == nil).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 820)
        .onAppear { if let v = library.variants, v.rel == rel { looks = v.looks } }
    }

    private func run() async {
        loading = true; chosen = nil; saved = nil
        looks = await library.makeVariants(for: rel, hint: hint)
        library.variants = (rel, looks)
        loading = false
    }
}

/// "Make web gallery": a self-contained folder (index.html + photos) to put on the NAS, iCloud Drive, or send.
struct GallerySheet: View {
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var engine: SyncEngine
    @Environment(\.dismiss) private var dismiss
    let targets: [String]
    let defaultTitle: String
    @State private var title = ""
    @State private var where_ = 0          // 0 library Albums, 1 NAS, 2 iCloud Drive
    @State private var size = 2048

    private var nasRoot: URL? {
        engine.nasTarget.flatMap { t in t.mountedRoot().map { t.subpath.isEmpty ? $0 : $0.appendingPathComponent(t.subpath) } }
    }
    private var iCloud: URL? {
        let u = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Web gallery of \(targets.count) photo\(targets.count == 1 ? "" : "s")").font(.title2.bold())
            Text("Builds a folder with index.html, a thumbnail grid and a full-screen viewer (arrow keys, download). Edited versions are used where they exist. Open it in any browser, or share the folder: a Synology File Station share link, iCloud Drive “Share”, or zip it.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Title", text: $title).textFieldStyle(.roundedBorder)
            Picker("Save to", selection: $where_) {
                Text("Library › Albums").tag(0)
                if nasRoot != nil { Text("NAS › Galleries").tag(1) }
                if iCloud != nil { Text("iCloud Drive › R5 Galleries").tag(2) }
            }
            Picker("Photo size", selection: $size) {
                Text("1600 px (smaller)").tag(1600); Text("2048 px").tag(2048); Text("3000 px (sharper)").tag(3000)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Build gallery") {
                    let dest: URL? = where_ == 1 ? nasRoot?.appendingPathComponent("Galleries") : where_ == 2 ? iCloud?.appendingPathComponent("R5 Galleries") : nil
                    let t = title.isEmpty ? defaultTitle : title, rels = targets, px = size
                    dismiss()
                    Task {
                        if let dir = await library.makeGallery(rels: rels, title: t, destination: dest, maxPixel: px) {
                            NSWorkspace.shared.activateFileViewerSelecting([dir.appendingPathComponent("index.html")])
                        }
                    }
                }.keyboardShortcut(.defaultAction).disabled(targets.isEmpty)
            }
        }
        .padding(20).frame(width: 480)
        .onAppear { title = defaultTitle }
    }
}
