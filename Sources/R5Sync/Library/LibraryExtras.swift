import Foundation
import CoreGraphics

// MARK: - Shoots (events spanning one or more day folders)

struct Shoot: Identifiable, Equatable {
    var id: String { folders.first ?? "" }   // first day folder
    var folders: [String]                    // chronological
    var count: Int
    var name: String?
    var title: String { name ?? Shoot.dateLabel(folders) }
    static func dateLabel(_ folders: [String]) -> String {
        let inF = DateFormatter(); inF.dateFormat = "yyyy-MM-dd"; inF.locale = Locale(identifier: "en_US_POSIX")
        let outF = DateFormatter(); outF.dateFormat = "MMM d, yyyy"
        guard let a = folders.first, let d1 = inF.date(from: a) else { return folders.first ?? "Shoot" }
        guard folders.count > 1, let b = folders.last, let d2 = inF.date(from: b) else { return outF.string(from: d1) }
        let short = DateFormatter(); short.dateFormat = "MMM d"
        return short.string(from: d1) + " – " + outF.string(from: d2)
    }
    var json: [String: Any] { ["id": id, "folders": folders, "count": count, "name": name ?? NSNull(), "title": title] }
}

/// A look Claude proposed for one photo, rendered small so you can choose.
struct LookVariant: Identifiable {
    let id = UUID()
    var name: String
    var summary: String
    var recipe: EditRecipe
    var preview: URL
}

/// A sample of a bulk AI edit waiting for approval before the rest is sent.
struct PendingBatch {
    var sample: [String]
    var remaining: [String]
    var options: AIEditOptions
    var sampleCostUSD: Double
    var estimateUSD: Double
}

extension LibraryEngine {
    // MARK: Shoots

    /// Day folders grouped into shoots: consecutive calendar days belong together (a weekend competition, a trip).
    var shoots: [Shoot] { memoized("shoots") { computeShoots() } }

    /// Visible (not hidden) photos per day folder, for sidebar badges.
    var visibleCounts: [String: Int] {
        memoized("visibleCounts") {
            var n: [String: Int] = [:]
            for r in catalog.records.values where !r.isHidden { n[r.folder, default: 0] += 1 }
            return n
        }
    }

    private func computeShoots() -> [Shoot] {
        let inF = DateFormatter(); inF.dateFormat = "yyyy-MM-dd"; inF.locale = Locale(identifier: "en_US_POSIX")
        let folders = catalog.folders.sorted { $0.name < $1.name }
        let names = shootNames
        var out: [Shoot] = []
        var prev: Date?
        for f in folders {
            let d = inF.date(from: f.name)
            if let d, let p = prev, d.timeIntervalSince(p) <= 86400 * 1.5, !out.isEmpty {
                out[out.count - 1].folders.append(f.name); out[out.count - 1].count += f.count
            } else {
                out.append(Shoot(folders: [f.name], count: f.count))
            }
            prev = d
        }
        for i in out.indices { out[i].name = names[out[i].id] }
        return out.reversed()   // newest first, like the day list
    }

    func shoot(containing folder: String) -> Shoot? { shoots.first { $0.folders.contains(folder) } }

    /// Names keyed by the shoot's first day folder (.r5sync/shoots.json).
    var shootNames: [String: String] {
        get { readNames("shoots.json") }
        set { writeNames("shoots.json", newValue) }
    }

    func renameShoot(_ id: String, to name: String?) {
        var n = shootNames
        n[id] = name?.trimmingCharacters(in: .whitespaces).isEmpty == false ? name : nil
        shootNames = n
    }

    /// Claude (small model) names each unnamed shoot from its best few frames, scene names and keywords. ≈ $0.01 a shoot.
    func nameShoots(all: Bool = false) async {
        let todo = shoots.filter { all || $0.name == nil }
        guard !todo.isEmpty else { say("Every shoot already has a name"); return }
        guard let auth = await ClaudeClient.auth() else { say("Add a Claude API key in Settings first"); return }
        let client = ClaudeClient(auth: auth, feature: "shoots", model: ClaudeClient.smallModel)
        guard begin("shoots", "Naming \(todo.count) shoot(s)…", total: todo.count) else { return }
        let scenes = sceneNames
        var names = shootNames
        var usd = 0.0
        let schema: [String: Any] = ["type": "object", "additionalProperties": false, "required": ["name"],
                                     "properties": ["name": ["type": "string"]]]
        for s in todo where !cancelRequested {
            job?.current = s.title
            let recs = catalog.records.values.filter { s.folders.contains($0.folder) && !$0.isVideo && !$0.isHidden }
            let best = recs.sorted { ($0.score ?? 0) > ($1.score ?? 0) }.prefix(3)
            let parts: [ClaudeClient.ImagePart] = best.compactMap { r in
                ClaudeClient.jpeg(from: ThumbnailCache.previewURL(root: root, rel: r.rel), maxPixel: 384).map { .init(label: "Photo:", jpeg: $0) }
            }
            let sceneList = scenes.filter { k, _ in s.folders.contains { k.hasPrefix($0 + "#") } }.values.sorted().joined(separator: "; ")
            var counts: [String: Int] = [:]
            for r in recs { for k in r.keywords ?? [] { counts[k, default: 0] += 1 } }
            let top: [String] = counts.sorted { $0.value > $1.value }.prefix(12).map { $0.key }
            let kw = top.joined(separator: ", ")
            var prompt = "Dates: \(s.title). \(recs.count) photos."
            if !sceneList.isEmpty { prompt += " Scenes: \(sceneList)." }
            if !kw.isEmpty { prompt += " Common keywords: \(kw)." }
            prompt += " Name this shoot."
            do {
                let (json, usage) = try await client.structured(
                    system: Self.withHouseStyle("You title photo shoots for a photographer's library. 2–5 words naming the event or subject (e.g. “Nutcracker dress rehearsal”, “Lake Tahoe weekend”, “Spring soccer finals”). No dates, no people's names, no quotes."),
                    images: parts, prompt: prompt, schema: schema, effort: "low")
                usd += ClaudeClient.usd(usage)
                if let n = json["name"] as? String, !n.isEmpty { names[s.id] = n }
            } catch { log?.warn("Naming \(s.title) failed: \(error.localizedDescription)") }
            job?.index += 1
        }
        shootNames = names
        job?.costUSD = usd
        finish(String(format: "Named %d shoot(s) (≈ $%.2f)", todo.count, usd))
    }

    // MARK: Review progress (taste learning)

    /// Your own picks and hides; the taste model starts blending in at 8 of each.
    var tasteProgress: (picks: Int, hides: Int, needed: Int) {
        let r = catalog.records.values
        return (r.filter { $0.flag == .pick }.count, r.filter { $0.flag == .hidden }.count, 8)
    }

    /// Photos to review quickly: not flagged by you yet, best-scored first within capture order.
    func reviewQueue(folder: String?) -> [String] {
        catalog.sorted(folder: folder, filter: .all).filter { $0.flag == .none && !$0.isVideo }.map(\.rel)
    }

    // MARK: Search everywhere

    /// Searches this library and any other known library (the NAS), using each one's saved catalog — no rescans.
    func searchEverywhere(_ query: String, otherRoots: [URL]) -> [(location: String, root: URL, record: PhotoRecord)] {
        var out = search(query).map { ("This library", root, $0) }
        for other in otherRoots where other.standardizedFileURL != root.standardizedFileURL {
            let saved = Catalog(root: other)
            guard !saved.records.isEmpty else { continue }
            let probe = LibrarySearch(catalog: saved)
            out += probe.search(query).map { ("NAS", other, $0) }
        }
        return out
    }

    // MARK: Edit one, apply to the scene

    /// Claude edits the best frame of the photo's scene; the same settings (minus crop/straighten) go to every other
    /// photo in that scene for free, so a routine looks consistent.
    func aiEditScene(of rel: String, options: AIEditOptions) async {
        guard let rec = catalog[rel], let sc = rec.scene else {
            say("This photo has no scene yet — run Curate first"); return
        }
        let members = catalog.records.values.filter { $0.folder == rec.folder && $0.scene == sc && !$0.isVideo && !$0.isHidden }
        guard let best = members.max(by: { ($0.score ?? 0) < ($1.score ?? 0) }) else { return }
        let before = Set(catalog[best.rel]?.edits ?? [])
        var o = options; o.consistentLook = false
        await aiEdit(rels: [best.rel], options: o)
        guard let newEdit = catalog[best.rel]?.edits.first(where: { !before.contains($0) }),
              let recipe = recipe(forEdit: newEdit) else { say("The edit of the best frame failed; nothing applied"); return }
        let others = members.map(\.rel).filter { $0 != best.rel }.sorted()
        if !others.isEmpty { await applyRecipe(recipe, to: others, source: newEdit) }
        say("Scene edited: Claude developed \(best.name), its look was applied to \(others.count) more (free)")
    }

    // MARK: Look variants

    /// Claude proposes three distinct looks for one photo in a single request; each is rendered small to compare.
    func makeVariants(for rel: String, hint: String = "") async -> [LookVariant] {
        guard let auth = await ClaudeClient.auth() else { say("Add a Claude API key in Settings first"); return [] }
        let client = ClaudeClient(auth: auth, feature: "variants")
        await buildThumbnails(rels: [rel])
        guard let jpg = ClaudeClient.jpeg(from: previewURL(rel), maxPixel: 1568, quality: 0.85) else { say("No preview"); return [] }
        guard begin("variants", "Asking Claude for 3 looks…", total: 4) else { return [] }
        var one = Self.editSchema
        var props = one["properties"] as! [String: Any]
        props["name"] = ["type": "string"]
        one["properties"] = props
        one["required"] = (one["required"] as! [String]) + ["name"]
        let schema: [String: Any] = ["type": "object", "additionalProperties": false, "required": ["looks"],
                                     "properties": ["looks": ["type": "array", "items": one]]]
        var prompt = "Propose exactly three clearly different, tasteful looks for this photo (for example natural, bold, and a stylized grade). Give each a 1–3 word name and a one-sentence summary."
        if !hint.isEmpty { prompt += " The photographer wants: \(hint)." }
        if let m = catalog[rel]?.exposureSummary { prompt += " Camera settings: \(m)." }
        var out: [LookVariant] = []
        do {
            let (json, usage) = try await client.structured(system: Self.withHouseStyle(AISettings.prompt("edit", default: Self.editSystem)),
                                                            images: [.init(label: "Photo:", jpeg: jpg)], prompt: prompt, schema: schema)
            job?.costUSD = ClaudeClient.usd(usage); job?.index = 1
            let dir = catalog.metaDir.appendingPathComponent("variants/" + rel, isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let src = originalURL(rel)
            for (i, look) in (json["looks"] as? [[String: Any]] ?? []).prefix(3).enumerated() {
                guard let d = try? JSONSerialization.data(withJSONObject: look),
                      let recipe = try? JSONDecoder().decode(EditRecipe.self, from: d).clamped() else { continue }
                let url = dir.appendingPathComponent("look\(i + 1).jpg")
                try await Task.detached {
                    let img = try Develop.render(src, recipe: recipe, maxPixel: 1200)
                    try Develop.write(img, to: url, format: .jpeg, quality: 0.85, metadataFrom: src)
                }.value
                out.append(LookVariant(name: look["name"] as? String ?? "Look \(i + 1)", summary: look["summary"] as? String ?? "",
                                       recipe: recipe, preview: url))
                job?.index = i + 2
            }
        } catch { say("Variants failed: \(error.localizedDescription)") }
        finish(String(format: "%d looks ready (≈ $%.2f)", out.count, job?.costUSD ?? 0))
        return out
    }

    /// Keeps a variant: renders it full size into Edits/, and optionally saves it as a reusable (free) preset.
    @discardableResult
    func adoptVariant(_ v: LookVariant, for rel: String, presetName: String?) async -> String? {
        if let n = presetName?.trimmingCharacters(in: .whitespaces), !n.isEmpty {
            AISettings.savePreset(StylePreset(name: n, instruction: v.summary, referencePath: rel, recipe: v.recipe.withoutGeometry))
            say("Saved look “\(n)” — apply it to any photo for free from the AI Edit menu")
        }
        return try? await rerender(original: rel, recipe: v.recipe)
    }

    // MARK: Sample first, then the rest

    /// Edits a small, spread-out sample now; the rest waits in `pendingBatch` until you approve it.
    func aiEditWithSample(rels: [String], options: AIEditOptions, sampleSize: Int = 3) async {
        let photos = rels.filter { !Catalog.isVideo($0) }
        guard photos.count > sampleSize + 1 else { await aiEdit(rels: photos, options: options); return }
        let step = Double(photos.count) / Double(sampleSize)
        let sample = (0..<sampleSize).map { photos[min(photos.count - 1, Int(Double($0) * step + step / 2))] }
        let rest = photos.filter { !sample.contains($0) }
        var o = options; o.economy = false
        await aiEdit(rels: sample, options: o)
        let spent = lastJob?.costUSD ?? 0
        pendingBatch = PendingBatch(sample: sample, remaining: rest, options: options, sampleCostUSD: spent,
                                    estimateUSD: aiEditEstimate(count: rest.count, economy: true))
        say(String(format: "Sample of %d edited (≈ $%.2f). Review them, then approve the other %d (≈ $%.2f at batch price).",
                   sample.count, spent, rest.count, pendingBatch!.estimateUSD))
    }

    func approvePendingBatch(economy: Bool = true) async {
        guard let p = pendingBatch else { return }
        pendingBatch = nil
        var o = p.options; o.economy = economy
        await aiEdit(rels: p.remaining, options: o)
    }

    // MARK: Web gallery

    /// A self-contained web gallery (index.html + photos) of the given photos, newest edit of each.
    /// Put it on the NAS (Web Station / File Station share link), iCloud Drive, or zip it to send.
    func makeGallery(rels: [String], title: String, destination: URL?, maxPixel: Int = 2048) async -> URL? {
        let photos = catalog.sorted().map(\.rel).filter { Set(rels).contains($0) && !Catalog.isVideo($0) }
        guard !photos.isEmpty else { say("Nothing to put in a gallery"); return nil }
        let safe = title.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        let dir = (destination ?? root.appendingPathComponent("Albums", isDirectory: true)).appendingPathComponent(safe + " (web)", isDirectory: true)
        guard begin("gallery", "Building web gallery “\(title)” (\(photos.count) photos)…", total: photos.count) else { return nil }
        let root = self.root
        let edits = Dictionary(uniqueKeysWithValues: photos.map { ($0, catalog[$0]?.edits.last(where: { !Catalog.isVideo($0) })) })
        let captions = Dictionary(uniqueKeysWithValues: photos.map { ($0, catalog[$0]?.caption ?? "") })
        do {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("photos"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("thumbs"), withIntermediateDirectories: true)
        } catch { say("Can't write the gallery: \(error.localizedDescription)"); finish("Gallery failed"); return nil }
        let names = ResultBox2()
        await forEach(photos, width: 4, name: { $0 }) { rel in
            let original = root.appendingPathComponent(rel)
            let src = edits[rel].flatMap { $0 }.map { root.appendingPathComponent($0) } ?? original
            let base = original.deletingPathExtension().lastPathComponent
            let big = try Develop.embeddedPreview(src, maxPixel: maxPixel)
            try Develop.write(big, to: dir.appendingPathComponent("photos/\(base).jpg"), format: .jpeg, quality: 0.86, metadataFrom: src)
            try ThumbnailCache.write(ThumbnailCache.resize(big, maxPixel: 600), to: dir.appendingPathComponent("thumbs/\(base).jpg"), quality: 0.8)
            await names.add(rel, base)
        }
        let made = Dictionary(uniqueKeysWithValues: await names.items)
        let items = photos.compactMap { rel in made[rel].map { (base: $0, caption: captions[rel] ?? "") } }
        let html = Self.galleryHTML(title: title, items: items)
        try? html.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        finish("Web gallery ready: \(dir.path) — open index.html, or share the folder")
        return dir
    }

    nonisolated static func galleryHTML(title: String, items: [(base: String, caption: String)]) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
             .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let tiles = items.enumerated().map { i, it in
            "<a href=\"photos/\(esc(it.base)).jpg\" data-i=\"\(i)\" title=\"\(esc(it.caption))\"><img loading=\"lazy\" src=\"thumbs/\(esc(it.base)).jpg\" alt=\"\(esc(it.caption))\"></a>"
        }.joined(separator: "\n")
        return """
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(esc(title))</title>
        <style>
        :root{color-scheme:dark}body{margin:0;background:#111;color:#eee;font:15px -apple-system,system-ui,sans-serif}
        header{padding:28px 20px 8px}h1{margin:0;font-weight:600;font-size:24px}p{margin:4px 0 0;color:#999}
        main{display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:6px;padding:14px 20px 40px}
        main a{display:block;aspect-ratio:3/2;overflow:hidden;border-radius:6px;background:#222}
        main img{width:100%;height:100%;object-fit:cover;transition:transform .2s}main a:hover img{transform:scale(1.03)}
        #lb{position:fixed;inset:0;background:rgba(0,0,0,.94);display:none;align-items:center;justify-content:center}
        #lb.on{display:flex}#lb img{max-width:96vw;max-height:88vh;object-fit:contain}
        #cap{position:fixed;bottom:14px;left:0;right:0;text-align:center;color:#bbb}
        .nav{position:fixed;top:50%;font-size:44px;color:#fff;opacity:.6;cursor:pointer;user-select:none;padding:20px}
        #prev{left:6px}#next{right:6px}#close{top:10px;right:16px;position:fixed;font-size:30px;cursor:pointer;opacity:.7}
        #dl{position:fixed;top:14px;left:18px;color:#ccc}
        </style></head><body>
        <header><h1>\(esc(title))</h1><p>\(items.count) photos</p></header>
        <main>
        \(tiles)
        </main>
        <div id="lb"><img id="big" alt=""><span id="prev" class="nav">‹</span><span id="next" class="nav">›</span>
        <span id="close">✕</span><a id="dl" download>Download</a><div id="cap"></div></div>
        <script>
        const a=[...document.querySelectorAll('main a')];let i=0;const lb=document.getElementById('lb'),big=document.getElementById('big'),cap=document.getElementById('cap'),dl=document.getElementById('dl');
        function show(n){i=(n+a.length)%a.length;big.src=a[i].href;dl.href=a[i].href;cap.textContent=a[i].title||'';lb.classList.add('on')}
        a.forEach((x,n)=>x.onclick=e=>{e.preventDefault();show(n)});
        document.getElementById('prev').onclick=()=>show(i-1);document.getElementById('next').onclick=()=>show(i+1);
        document.getElementById('close').onclick=()=>lb.classList.remove('on');
        document.onkeydown=e=>{if(!lb.classList.contains('on'))return;if(e.key==='ArrowLeft')show(i-1);if(e.key==='ArrowRight')show(i+1);if(e.key==='Escape')lb.classList.remove('on')};
        </script></body></html>
        """
    }
}

/// Search over a catalog that isn't the open library (e.g. the NAS's saved catalog).
struct LibrarySearch {
    let catalog: Catalog
    func search(_ query: String) -> [PhotoRecord] {
        let terms = query.lowercased().split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return [] }
        return catalog.sorted().filter { r in
            var fields: [String] = [r.name, r.folder]
            fields.append(r.caption ?? ""); fields.append(r.ai?.note ?? ""); fields.append(r.auto?.label ?? "")
            fields.append(r.exposureSummary ?? ""); fields.append(r.lens ?? "")
            fields.append(contentsOf: r.keywords ?? []); fields.append(contentsOf: r.analysis?.tags ?? [])
            let hay = fields.joined(separator: " ").lowercased()
            return terms.allSatisfy { hay.contains($0) }
        }
    }
}
