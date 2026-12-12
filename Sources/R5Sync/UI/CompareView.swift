import SwiftUI
import AppKit

/// Side-by-side culling for 2–4 photos. Zoom and pan are linked, so you can check focus on the same spot in each.
struct CompareView: View {
    @EnvironmentObject var library: LibraryEngine
    @EnvironmentObject var nav: Navigator
    let rels: [String]
    @State private var focus = 0
    @State private var states: [ZoomState] = (0..<4).map { _ in ZoomState() }
    @State private var link = ZoomLink()
    @State private var keyMonitor: Any?

    var body: some View {
        let shown = Array(rels.prefix(4))
        VStack(spacing: 2) {
            if shown.count == 4 {
                HStack(spacing: 2) { pane(0, shown); pane(1, shown) }
                HStack(spacing: 2) { pane(2, shown); pane(3, shown) }
            } else {
                HStack(spacing: 2) { ForEach(shown.indices, id: \.self) { pane($0, shown) } }
            }
        }
        .background(Color.black)
        .toolbar {
            ToolbarItemGroup(placement: .principal) {
                Text("Comparing \(shown.count)").foregroundStyle(.secondary)
                Button { nav.compare = nil } label: { Label("Done", systemImage: "square.grid.2x2") }.help("Back to the grid (Esc)")
            }
        }
        .onAppear(perform: installKeys)
        .onDisappear { if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil } }
    }

    private func pane(_ i: Int, _ shown: [String]) -> some View {
        let rel = shown[i]
        let r = library.catalog[rel]
        _ = library.revision
        return VStack(spacing: 0) {
            ZoomableImage(previewURL: library.previewURL(rel), fullURL: library.originalURL(rel), state: states[i], link: link)
                .overlay(alignment: .bottomTrailing) { if i == shown.count - 1 { ZoomControls(state: states[i]) } }
            HStack(spacing: 8) {
                Text(r?.name ?? rel).font(.callout.weight(.semibold))
                StarsView(rating: r?.rating ?? 0) { library.setRating($0, for: [rel]) }
                if let s = r?.score { Text("Score \(Int(s))").font(.caption).foregroundStyle(.secondary) }
                if r?.isBest == true { Image(systemName: "crown.fill").foregroundStyle(.yellow) }
                Spacer()
                Button { library.setFlag(.pick, for: [rel]) } label: { Image(systemName: r?.flag == .pick ? "star.fill" : "star") }
                    .help("Pick (P)")
                Button { library.setFlag(.hidden, for: [rel]) } label: { Image(systemName: "eye.slash") }
                    .foregroundStyle(r?.flag == .hidden ? .red : .secondary).help("Hide (X)")
                Button { nav.compare = nil; nav.open(rel) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .help("Open in the viewer (Return)")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(focus == i ? Color.accentColor.opacity(0.35) : Color(nsColor: .windowBackgroundColor))
            .contentShape(Rectangle())
            .onTapGesture { focus = i }
        }
        .overlay(Rectangle().stroke(focus == i ? Color.accentColor : .clear, lineWidth: 2))
        .opacity(r?.isHidden == true ? 0.55 : 1)
    }

    private func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if NSApp.keyWindow?.firstResponder is NSText || NSApp.keyWindow?.attachedSheet != nil
                || e.modifierFlags.contains(.command) { return e }
            let shown = Array(rels.prefix(4))
            let rel = shown[min(focus, shown.count - 1)]
            switch e.keyCode {
            case 123, 126: focus = (focus + shown.count - 1) % shown.count; return nil
            case 124, 125, 48: focus = (focus + 1) % shown.count; return nil
            case 53: nav.compare = nil; return nil
            case 36: nav.compare = nil; nav.open(rel); return nil
            default: break
            }
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "p": library.setFlag(.pick, for: [rel])
            case "x": library.setFlag(.hidden, for: [rel])
            case "u": library.setFlag(.none, for: [rel])
            case "0": library.setRating(nil, for: [rel])
            case let c? where ["1", "2", "3", "4", "5"].contains(c): library.setRating(Int(c), for: [rel])
            case "+", "=": states[0].zoomIn()
            case "-", "_": states[0].zoomOut()
            case "z": states[0].toggle()
            case "c": nav.compare = nil
            default: return e
            }
            return nil
        }
    }
}

/// Five clickable stars; clicking the current rating clears it.
struct StarsView: View {
    let rating: Int
    var size: Font = .caption
    let set: (Int?) -> Void
    var body: some View {
        HStack(spacing: 1) {
            ForEach(1...5, id: \.self) { n in
                Image(systemName: n <= rating ? "star.fill" : "star")
                    .font(size).foregroundStyle(n <= rating ? .yellow : .secondary)
                    .onTapGesture { set(n == rating ? nil : n) }
            }
        }
        .help("Your rating (1–5 keys, 0 clears)")
    }
}

/// "Open With" submenu: Lightroom, Photoshop, Preview… whatever can open the file.
struct OpenWithMenu: View {
    let url: URL
    var body: some View {
        Menu("Open With") {
            let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
            ForEach(apps, id: \.self) { app in
                Button(FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")) {
                    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                }
            }
            if apps.isEmpty { Text("No apps found") }
        }
    }
}
