import Foundation

/// "Ask R5 Sync": Claude with tools over the photo library. It can search, look at photos, flag, curate,
/// AI-edit (always into new copies), refine edits, export and caption — so a request like
/// "hide every shot where her eyes are closed, pick the 5 best solos, give them a warm film look and
/// export them at 2048 px" becomes a handful of tool calls.
///
/// Runs a manual tool-use loop on the Messages API inside the app (all tools act on local files).
@MainActor
final class LibraryAssistant: ObservableObject {
    struct Entry: Identifiable {
        enum Kind { case user, assistant, tool, error }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    @Published private(set) var transcript: [Entry] = []
    @Published private(set) var running = false
    @Published private(set) var costUSD = 0.0
    private var messages: [[String: Any]] = []
    private var cancel = false
    let library: LibraryEngine

    init(library: LibraryEngine) { self.library = library }

    nonisolated static let defaultSystem = """
    You are the assistant inside R5 Sync, a photographer's library app. You help cull, organize, edit and export \
    photos using the tools provided. Paths are library-relative (e.g. "2026-12-12/4P0A6100.CR3"). Folders are \
    shoot days. Originals are never modified: AI edits and exports always create new files (in Edits/ and Exports/ \
    next to the originals). Flags are reversible.

    How to work:
    - Find candidates with find_photos (it searches names, AI captions/keywords, on-device scene tags, curation \
    verdicts and notes). Use view_photos to actually look before judging content (eyes closed, smiles, a \
    specific person or costume, composition). Look at small sizes in batches; use large only for close calls.
    - Curation verdicts: best (best of set), groupPick (best of a burst), similar (weaker duplicate), keep, \
    blurry / badExposure / utility (auto-hidden). User flags (pick / hidden) override verdicts.
    - For edits, prefer one edit_photos call per look with all target paths (consistent results). Use presets \
    when they fit. To tweak an existing edit, use refine_edit rather than re-editing from scratch.
    - Large or paid batch operations may require confirm=true; if a tool says confirmation is needed, ask the user \
    and stop.
    - When done, reply briefly: what you did, which files were created, and anything you were unsure about.
    """

    func reset() {
        messages = []
        transcript = []
        costUSD = 0
    }

    func stop() { cancel = true }

    func ask(_ prompt: String) async {
        guard !running else { return }
        guard let auth = await ClaudeClient.auth() else {
            transcript.append(.init(kind: .error, text: "Add a Claude API key in Settings first."))
            return
        }
        let client = ClaudeClient(auth: auth, feature: "assistant")
        running = true; cancel = false
        defer { running = false }
        transcript.append(.init(kind: .user, text: prompt))
        messages.append(["role": "user", "content": [["type": "text", "text": prompt]]])
        let system = LibraryEngine.withHouseStyle(AISettings.prompt("assistant", default: Self.defaultSystem))
            + "\n\nLibrary right now: \(compactSummary())"

        for _ in 0..<30 {
            if cancel { transcript.append(.init(kind: .error, text: "Stopped.")); return }
            let body: [String: Any] = [
                "model": ClaudeClient.model,
                "max_tokens": 16000,
                "system": system,
                "tools": Self.tools,
                "messages": messages,
                "output_config": ["effort": "medium"],
            ]
            let obj: [String: Any]
            do { obj = try await client.post(body) } catch {
                transcript.append(.init(kind: .error, text: error.localizedDescription))
                messages.removeLast()   // drop the unanswered user turn so the chat can continue
                return
            }
            costUSD += ClaudeClient.usd(ClaudeClient.usage(obj))
            let content = obj["content"] as? [[String: Any]] ?? []
            messages.append(["role": "assistant", "content": content])   // keep every block (thinking included) unchanged
            for b in content where b["type"] as? String == "text" {
                if let t = b["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    transcript.append(.init(kind: .assistant, text: t))
                }
            }
            if obj["stop_reason"] as? String == "refusal" {
                transcript.append(.init(kind: .error, text: "Claude declined this request."))
                messages.removeLast(2)
                return
            }
            let uses = content.filter { $0["type"] as? String == "tool_use" }
            guard obj["stop_reason"] as? String == "tool_use", !uses.isEmpty else { return }

            var results: [[String: Any]] = []
            for use in uses {
                let name = use["name"] as? String ?? "?"
                let input = use["input"] as? [String: Any] ?? [:]
                let id = use["id"] as? String ?? ""
                transcript.append(.init(kind: .tool, text: "\(name) \(Self.brief(input))"))
                do {
                    let blocks = try await run(name, input)
                    results.append(["type": "tool_result", "tool_use_id": id, "content": blocks])
                } catch {
                    transcript.append(.init(kind: .error, text: "\(name): \(error.localizedDescription)"))
                    results.append(["type": "tool_result", "tool_use_id": id, "is_error": true,
                                    "content": [["type": "text", "text": error.localizedDescription]]])
                }
            }
            messages.append(["role": "user", "content": results])
        }
        transcript.append(.init(kind: .error, text: "Stopped after 30 steps."))
    }

    // MARK: Tools

    private static func obj(_ props: [String: Any], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": props, "required": required, "additionalProperties": false]
    }
    private static let paths: [String: Any] = ["type": "array", "items": ["type": "string"], "description": "Library-relative photo paths"]

    static let tools: [[String: Any]] = [
        ["name": "find_photos",
         "description": "Search the library. Returns matching photos with capture time, camera settings, curation verdict, score, flags, AI notes, captions, scene tags and existing edits.",
         "input_schema": obj([
            "query": ["type": "string", "description": "Words to match (all must match). Empty = everything."],
            "folder": ["type": "string", "description": "Day folder, e.g. 2026-12-12. Omit for all."],
            "filter": ["type": "string", "enum": ["all", "best", "picks", "hidden", "edited"],
                       "description": "all = visible photos; hidden = auto/user hidden; picks includes best"],
            "limit": ["type": "integer", "description": "Max results (default 60)"],
         ])],
        ["name": "view_photos",
         "description": "Look at photos. small ≈ 512 px (up to 16 per call), large ≈ 1280 px (up to 4). Edited copies (paths inside Edits/) can be viewed too.",
         "input_schema": obj(["paths": paths, "size": ["type": "string", "enum": ["small", "large"]]], required: ["paths"])],
        ["name": "set_flag",
         "description": "Flag photos as pick or hidden, or clear the flag (back to the automatic verdict). Reversible.",
         "input_schema": obj(["paths": paths, "flag": ["type": "string", "enum": ["pick", "hidden", "clear"]]], required: ["paths", "flag"])],
        ["name": "edit_photos",
         "description": "AI-develop photos from their RAW files into NEW copies (originals untouched). Give a plain-language look and/or a preset name and/or a reference photo whose look to match. Returns the new file paths.",
         "input_schema": obj([
            "paths": paths,
            "instruction": ["type": "string"],
            "preset": ["type": "string", "description": "Name of a style preset (see list_presets)"],
            "reference_path": ["type": "string", "description": "Photo whose color/mood to match"],
            "max_pixel": ["type": "integer", "description": "Long edge of the output; 0 = full resolution (default)"],
            "confirm": ["type": "boolean", "description": "Set true only after the user approved a large/paid batch"],
         ], required: ["paths"])],
        ["name": "refine_edit",
         "description": "Tweak an existing AI edit: loads its recipe, applies your changes, renders another new copy. Values are absolute settings of the recipe (e.g. temperature 600 = +600 K vs. camera).",
         "input_schema": obj([
            "edit_path": ["type": "string", "description": "Path of the edited copy (inside Edits/)"],
            "changes": ["type": "object", "description": "Recipe fields to set: exposure, temperature, tint, contrast, highlights, shadows, whites, blacks, vibrance, saturation, clarity, sharpening, noiseReduction, vignette, straighten, crop {x,y,width,height}"],
         ], required: ["edit_path", "changes"])],
        ["name": "export_photos",
         "description": "Make resized copies into <day>/Exports/<size>px/. Fast mode uses the camera's JPEG; from_raw renders the RAW.",
         "input_schema": obj([
            "paths": paths,
            "max_pixel": ["type": "integer", "description": "Long edge, e.g. 1080, 2048, 3840; 0 = full size"],
            "format": ["type": "string", "enum": ["jpeg", "heic"]],
            "from_raw": ["type": "boolean"],
         ], required: ["paths"])],
        ["name": "curate",
         "description": "Re-run curation for a day folder (or all): on-device analysis, grouping of bursts, hiding blurry/unusable frames, best-of-set. use_ai adds Claude's review (costs money).",
         "input_schema": obj(["folder": ["type": "string"], "use_ai": ["type": "boolean"], "confirm": ["type": "boolean"]])],
        ["name": "describe_photos",
         "description": "Write AI captions and search keywords for photos (stored in the library and in XMP sidecars when exported for Lightroom).",
         "input_schema": obj(["paths": paths, "confirm": ["type": "boolean"]], required: ["paths"])],
        ["name": "list_presets",
         "description": "List saved style presets (name, instruction, reference photo).",
         "input_schema": obj([:])],
        ["name": "save_preset",
         "description": "Save a reusable style preset for future edits.",
         "input_schema": obj(["name": ["type": "string"], "instruction": ["type": "string"], "reference_path": ["type": "string"]],
                             required: ["name", "instruction"])],
        ["name": "write_lightroom_ratings",
         "description": "Write XMP sidecars (stars, reject, color label, caption, keywords) so Lightroom / Capture One pick up the curation.",
         "input_schema": obj(["folder": ["type": "string"]])],
    ]

    private func text(_ s: String) -> [[String: Any]] { [["type": "text", "text": s]] }
    private func json(_ o: Any) -> [[String: Any]] {
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
        return text(String(data: d, encoding: .utf8) ?? "{}")
    }

    private func needsConfirm(_ input: [String: Any], usd: Double, count: Int) throws {
        if (usd > 1 || count > 25), input["confirm"] as? Bool != true {
            throw SyncError(String(format: "Needs confirmation: %d photo(s), estimated $%.2f. Ask the user, then call again with confirm=true.", count, usd))
        }
    }

    private func waitForIdle() async {
        while library.busy { try? await Task.sleep(nanoseconds: 300_000_000) }
    }

    private func run(_ name: String, _ input: [String: Any]) async throws -> [[String: Any]] {
        let ps = (input["paths"] as? [String] ?? []).filter { !$0.isEmpty }
        switch name {
        case "find_photos":
            let filter = LibraryFilter(rawValue: input["filter"] as? String ?? "all") ?? .all
            let res = library.search(input["query"] as? String ?? "", folder: input["folder"] as? String, filter: filter)
            let limit = input["limit"] as? Int ?? 60
            let rows = res.prefix(limit).map(compactRow)
            transcript.append(.init(kind: .tool, text: "→ \(res.count) photo(s)"))
            return json(["total": res.count, "returned": rows.count, "photos": rows])

        case "view_photos":
            let large = input["size"] as? String == "large"
            let chosen = Array(ps.prefix(large ? 4 : 16))
            var blocks: [[String: Any]] = []
            for p in chosen {
                let url: URL
                if p.contains("/Edits/") || p.contains("/Exports/") {
                    url = library.root.appendingPathComponent(p)
                } else {
                    try? ThumbnailCache.build(root: library.root, rel: p)
                    url = library.previewURL(p)
                }
                guard let jpg = jpegAny(url, maxPixel: large ? 1280 : 512) else {
                    blocks.append(["type": "text", "text": "\(p): not found"]); continue
                }
                blocks.append(["type": "text", "text": p])
                blocks.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpg.base64EncodedString()]])
            }
            if ps.count > chosen.count { blocks.append(["type": "text", "text": "Only the first \(chosen.count) shown; call again for the rest."]) }
            return blocks

        case "set_flag":
            let f = input["flag"] as? String
            let flag: UserFlag = f == "pick" ? .pick : f == "hidden" ? .hidden : .none
            library.setFlag(flag, for: ps)
            return text("Flagged \(ps.count) photo(s) as \(f ?? "clear").")

        case "edit_photos":
            guard !ps.isEmpty else { throw SyncError("No paths") }
            try needsConfirm(input, usd: library.aiEditEstimate(count: ps.count), count: ps.count)
            await waitForIdle()
            var o = AIEditOptions()
            o.instruction = input["instruction"] as? String ?? ""
            o.preset = input["preset"] as? String
            if let p = o.preset, AISettings.preset(named: p) == nil { throw SyncError("No preset named \(p)") }
            o.referencePath = input["reference_path"] as? String
            if let m = input["max_pixel"] as? Int, m > 0 { o.maxPixel = m }
            let before = Dictionary(uniqueKeysWithValues: ps.map { ($0, library.catalog[$0]?.edits.count ?? 0) })
            await library.aiEdit(rels: ps, options: o)
            let created = ps.flatMap { p in (library.catalog[p]?.edits ?? []).dropFirst(before[p] ?? 0) }
            return json(["created": created, "failed": library.lastJob?.failed ?? 0,
                         "cost_usd": ((library.lastJob?.costUSD ?? 0) * 100).rounded() / 100])

        case "refine_edit":
            guard let editPath = input["edit_path"] as? String else { throw SyncError("edit_path required") }
            let sidecarURL = library.root.appendingPathComponent(editPath).deletingPathExtension().appendingPathExtension("json")
            guard let d = try? Data(contentsOf: sidecarURL),
                  let side = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let original = side["original"] as? String,
                  var recipeObj = side["recipe"] as? [String: Any] else {
                throw SyncError("No recipe found next to \(editPath)")
            }
            for (k, v) in input["changes"] as? [String: Any] ?? [:] { recipeObj[k] = v }
            let recipe = try JSONDecoder().decode(EditRecipe.self, from: JSONSerialization.data(withJSONObject: recipeObj)).clamped()
            let out = try await library.rerender(original: original, recipe: recipe)
            // Sidecar for the refined copy, so it can be refined again.
            var newSide = side
            newSide["recipe"] = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe))) ?? [:]
            newSide["refined_from"] = editPath
            newSide["created"] = ISO8601DateFormatter().string(from: Date())
            let newSideURL = library.root.appendingPathComponent(out).deletingPathExtension().appendingPathExtension("json")
            try? JSONSerialization.data(withJSONObject: newSide, options: [.prettyPrinted, .sortedKeys]).write(to: newSideURL)
            return json(["created": out])

        case "export_photos":
            guard !ps.isEmpty else { throw SyncError("No paths") }
            await waitForIdle()
            var o = ExportOptions()
            if let m = input["max_pixel"] as? Int { o.maxPixel = m > 0 ? m : nil }
            if let f = (input["format"] as? String).flatMap(OutputFormat.init(rawValue:)) { o.format = f }
            o.fromRAW = input["from_raw"] as? Bool ?? false
            await library.export(rels: ps, options: o)
            return text("Exported \(ps.count - (library.lastJob?.failed ?? 0)) photo(s) to Exports/\(o.folderName) inside each day folder.")

        case "curate":
            let useAI = input["use_ai"] as? Bool ?? false
            if useAI {
                let e = library.aiCurateEstimate(folder: input["folder"] as? String)
                try needsConfirm(input, usd: e.usd, count: 0)
            }
            await waitForIdle()
            await library.curate(folder: input["folder"] as? String, ai: useAI)
            return json(library.summaryJSON().filter { ["best", "picks", "hidden", "analyzed", "photos"].contains($0.key) })

        case "describe_photos":
            guard !ps.isEmpty else { throw SyncError("No paths") }
            try needsConfirm(input, usd: ClaudeClient.estimateUSD(images: ps.count, pixelsLongEdge: 768, outputTokensEach: 200), count: ps.count / 4)
            await waitForIdle()
            await library.describe(rels: ps)
            return json(ps.compactMap { p in library.catalog[p].map { ["path": p, "caption": $0.caption ?? "", "keywords": $0.keywords ?? []] } })

        case "list_presets":
            return json(AISettings.allPresets.map { ["name": $0.name, "instruction": $0.instruction, "reference": $0.referencePath ?? ""] })

        case "save_preset":
            guard let n = input["name"] as? String, let ins = input["instruction"] as? String else { throw SyncError("name and instruction required") }
            AISettings.savePreset(.init(name: n, instruction: ins, referencePath: input["reference_path"] as? String))
            return text("Saved preset \(n).")

        case "write_lightroom_ratings":
            await waitForIdle()
            await library.writeXMP(folder: input["folder"] as? String)
            return text("XMP sidecars written.")

        default:
            throw SyncError("Unknown tool \(name)")
        }
    }

    private func compactRow(_ r: PhotoRecord) -> [String: Any] {
        var row: [String: Any] = ["path": r.rel]
        if let d = r.captureDate { row["time"] = Self.timeFmt.string(from: d) }
        if let e = r.exposureSummary { row["exposure"] = e }
        if let a = r.auto { row["verdict"] = a.rawValue }
        if r.flag != .none { row["flag"] = r.flag.rawValue }
        if let s = r.score { row["score"] = Int(s) }
        if let g = r.groupID { row["moment"] = g }
        if let n = r.ai?.note, !n.isEmpty { row["ai_note"] = n }
        if let c = r.caption { row["caption"] = c }
        if let t = r.analysis?.tags, !t.isEmpty { row["tags"] = t.prefix(5).joined(separator: ", ") }
        if let f = r.analysis?.faceCount, f > 0 { row["faces"] = f }
        if !r.edits.isEmpty { row["edits"] = r.edits }
        return row
    }

    private static let timeFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()

    private func compactSummary() -> String {
        let s = library.summaryJSON()
        let folders = (s["folders"] as? [[String: Any]] ?? []).map { "\($0["name"] ?? "")(\($0["photos"] ?? 0))" }.joined(separator: ", ")
        return "\(s["photos"] ?? 0) photos; folders: \(folders); best \(s["best"] ?? 0), picks \(s["picks"] ?? 0), hidden \(s["hidden"] ?? 0), analyzed \(s["analyzed"] ?? 0). Presets: \(AISettings.allPresets.map(\.name).joined(separator: ", "))."
    }

    private static func brief(_ input: [String: Any]) -> String {
        var parts: [String] = []
        for (k, v) in input.sorted(by: { $0.key < $1.key }) {
            if let a = v as? [Any] { parts.append("\(k): \(a.count) item(s)") }
            else { parts.append("\(k): \(String(describing: v).prefix(60))") }
        }
        return parts.joined(separator: ", ")
    }

    /// JPEG of any image file (cached preview or a full-size edit), downsized.
    private func jpegAny(_ url: URL, maxPixel: Int) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let d = ClaudeClient.jpeg(from: url, maxPixel: maxPixel) { return d }
        return nil
    }
}
