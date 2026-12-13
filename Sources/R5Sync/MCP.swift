import Foundation

/// `r5sync mcp`: a Model Context Protocol server over stdio, so Claude Desktop, Claude Code and other MCP
/// clients can drive R5 Sync with named tools. It's a thin layer over the app's local HTTP API.
///
/// Claude Code:     claude mcp add r5sync -- /usr/local/bin/r5sync mcp
/// Claude Desktop:  "mcpServers": { "r5sync": { "command": "/usr/local/bin/r5sync", "args": ["mcp"] } }
struct MCPServer {
    let cli: CLI

    private static func obj(_ props: [String: Any], _ required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": props, "required": required]
    }
    private static let paths: [String: Any] = ["type": "array", "items": ["type": "string"],
                                               "description": "Library-relative paths, e.g. 2026-12-12/4P0A6014.CR3"]
    private static let target: [String: Any] = [
        "paths": paths,
        "folder": ["type": "string", "description": "Shoot day folder, e.g. 2026-12-12"],
        "filter": ["type": "string", "enum": ["all", "best", "picks", "hidden", "edited", "videos"]],
    ]

    static let tools: [[String: Any]] = [
        ["name": "import_status", "description": "Cameras/cards connected, how many files are new, NAS state, diagnosis.",
         "inputSchema": obj([:])],
        ["name": "import_photos", "description": "Copy new photos from the camera/card into the library (or straight to the NAS with to='nas'). Starts in the background; poll import_status / import_progress.",
         "inputSchema": obj(["since": ["type": "string", "description": "48h, 7d, 2026-12-10 or ISO-8601"],
                             "until": ["type": "string"], "to": ["type": "string", "description": "'nas' or a folder path; omit for the library"]])],
        ["name": "import_progress", "description": "Progress of a running import.", "inputSchema": obj([:])],
        ["name": "library_summary", "description": "Counts (photos, best, picks, hidden, edited), shoot folders, running job.",
         "inputSchema": obj([:])],
        ["name": "find_photos", "description": "Search/list photos with curation verdicts, scores, flags, Claude notes, captions, tags and edits.",
         "inputSchema": obj(["query": ["type": "string"], "folder": ["type": "string"],
                             "filter": target["filter"]!, "limit": ["type": "integer"]])],
        ["name": "view_photos", "description": "Return photos as images to look at (≈768 px; up to 8 per call). Edited copies (Edits/…) work too.",
         "inputSchema": obj(["paths": paths], ["paths"])],
        ["name": "set_flag", "description": "Pick, hide or clear (back to automatic) photos. Reversible.",
         "inputSchema": obj(["paths": paths, "flag": ["type": "string", "enum": ["pick", "hidden", "clear"]]], ["paths", "flag"])],
        ["name": "set_rating", "description": "Your 1–5 star rating (0 clears). Written to Lightroom XMP.",
         "inputSchema": obj(["paths": paths, "rating": ["type": "integer", "minimum": 0, "maximum": 5]], ["paths", "rating"])],
        ["name": "curate", "description": "Run curation: on-device (free) hides blurry/unusable frames, groups bursts, picks best; ai=true adds Claude's review (costs money).",
         "inputSchema": obj(["folder": ["type": "string"], "ai": ["type": "boolean"]])],
        ["name": "export_photos", "description": "Make smaller copies into DAY/Exports/<size>px/.",
         "inputSchema": obj(target.merging(["max_pixel": ["type": "integer", "description": "1080, 2048, 3840; 0 = full"],
                                            "format": ["type": "string", "enum": ["jpeg", "heic"]],
                                            "from_raw": ["type": "boolean"]]) { a, _ in a })],
        ["name": "ai_edit", "description": "AI-develop photos from RAW into new copies in DAY/Edits/ (costs money; see estimate first).",
         "inputSchema": obj(target.merging(["instruction": ["type": "string"], "preset": ["type": "string"],
                                            "reference_path": ["type": "string"]]) { a, _ in a })],
        ["name": "render_recipe", "description": "Apply an explicit develop recipe (no AI, free) into a new copy. Keys: exposure, temperature (+warmer), tint (+magenta), contrast, highlights, shadows, whites, blacks, vibrance, saturation, clarity, sharpening, noiseReduction, vignette, straighten, crop{x,y,width,height}, subjectExposure, backgroundExposure, backgroundSaturation, backgroundBlur.",
         "inputSchema": obj(["path": ["type": "string"], "recipe": ["type": "object"]], ["path", "recipe"])],
        ["name": "apply_recipe", "description": "Copy an edited photo's settings (from = its Edits/… path) or an explicit recipe onto other photos. Free; crop/straighten are skipped unless geometry=true.",
         "inputSchema": obj(target.merging(["from": ["type": "string"], "recipe": ["type": "object"], "geometry": ["type": "boolean"]]) { a, _ in a })],
        ["name": "upload_google_photos", "description": "Upload photos (edits when they exist) to a Google Photos album. Requires Google sign-in in the app's Settings.",
         "inputSchema": obj(target.merging(["album": ["type": "string"]]) { a, _ in a })],
        ["name": "find_person", "description": "Find photos of the same person as the main face in a photo (on-device face matching; free). Optionally name them.",
         "inputSchema": obj(["path": ["type": "string"], "name": ["type": "string"]], ["path"])],
        ["name": "estimate_cost", "description": "Estimated USD for ai_edit on the given photos, or for AI curation (action='ai-curate').",
         "inputSchema": obj(target.merging(["action": ["type": "string", "enum": ["ai-edit", "ai-curate"]]]) { a, _ in a })],
        ["name": "describe_photos", "description": "AI captions + keywords (costs money).", "inputSchema": obj(target)],
        ["name": "list_presets", "description": "Style presets for ai_edit.", "inputSchema": obj([:])],
        ["name": "card_problems", "description": "Problem files on connected cards: empty on the card (unrecoverable) or failed to copy, with reasons.",
         "inputSchema": obj([:])],
        ["name": "retry_failed", "description": "Copy again only the files that failed last time.", "inputSchema": obj([:])],
        ["name": "check_card", "description": "Byte-for-byte check: read every Mac/NAS copy of a card's files and compare SHA-256. Long-running; poll card_check_result. Required before formatting.",
         "inputSchema": obj(["source": ["type": "string", "description": "Card name, e.g. EOS_DIGITAL (default: first card)"]])],
        ["name": "card_check_result", "description": "Result of the last byte-for-byte check and whether formatting is allowed (formatting itself is only done by the person, in the app).",
         "inputSchema": obj(["source": ["type": "string"]])],
        ["name": "list_shoots", "description": "Shoots (events spanning consecutive days) with names, day folders and counts.", "inputSchema": obj([:])],
        ["name": "name_shoots", "description": "Claude names unnamed shoots (≈ $0.01 each); all=true renames every shoot.",
         "inputSchema": obj(["all": ["type": "boolean"]])],
        ["name": "rename_shoot", "description": "Set a shoot's name (id = its first day folder); empty name reverts to dates.",
         "inputSchema": obj(["id": ["type": "string"], "name": ["type": "string"]], ["id"])],
        ["name": "review_progress", "description": "How many of your own picks/hides exist (taste learning needs 8 of each) and how many photos are unreviewed.",
         "inputSchema": obj(["folder": ["type": "string"]])],
        ["name": "search_everywhere", "description": "Search this library and the NAS library (older shoots) by captions, keywords, notes, names.",
         "inputSchema": obj(["query": ["type": "string"]], ["query"])],
        ["name": "enhance_photos", "description": "Final restoration pass → new copies in Edits/: denoise and gentle sharpening (Real-ESRGAN), optional face repair (GFPGAN). provider 'mac' (free, private, ~2 min/photo on an Intel Mac; 'fast' quality ~4× quicker) or 'cloud' (Replicate, ≈ $0.01/photo, needs a token). Claude plans each photo (skips unrecoverable ones) and checks the result (keep/soften/reject). Set estimate_only to get time and cost first. Poll library_status until the job ends.",
         "inputSchema": obj(["paths": ["type": "array", "items": ["type": "string"]], "folder": ["type": "string"], "filter": ["type": "string"],
                             "provider": ["type": "string", "enum": ["mac", "cloud"]],
                             "strength": ["type": "string", "enum": ["auto", "light", "medium", "strong"]],
                             "quality": ["type": "string", "enum": ["best", "fast"]], "faces": ["type": "boolean"],
                             "plan": ["type": "boolean"], "check": ["type": "boolean"], "look": ["type": "boolean"],
                             "from_raw": ["type": "boolean"], "estimate_only": ["type": "boolean"]])],
        ["name": "ai_edit_scene", "description": "Claude edits the best frame of the photo's scene; its look is applied to the rest of the scene for free.",
         "inputSchema": obj(["path": ["type": "string"], "instruction": ["type": "string"], "preset": ["type": "string"]], ["path"])],
        ["name": "make_looks", "description": "Claude proposes 3 different looks for one photo (≈ $0.05); returns names, summaries and preview JPEG paths. Then adopt_look keeps one.",
         "inputSchema": obj(["path": ["type": "string"], "hint": ["type": "string"]], ["path"])],
        ["name": "adopt_look", "description": "Keep look index 0–2 from make_looks as a full-size edit; preset_name also saves it as a free reusable preset.",
         "inputSchema": obj(["index": ["type": "integer"], "preset_name": ["type": "string"]], ["index"])],
        ["name": "ai_edit_sample", "description": "Bulk AI edit that edits 3 spread-out samples first; then pending_edits shows them and approve_edits runs the rest.",
         "inputSchema": obj(target.merging(["instruction": ["type": "string"], "preset": ["type": "string"], "economy": ["type": "boolean"]]) { a, _ in a })],
        ["name": "pending_edits", "description": "The sample edits waiting for approval and the estimated cost of the rest.", "inputSchema": obj([:])],
        ["name": "approve_edits", "description": "Run the rest of a sampled bulk edit (economy=true for batch price), or discard=true.",
         "inputSchema": obj(["economy": ["type": "boolean"], "discard": ["type": "boolean"]])],
        ["name": "make_gallery", "description": "Build a self-contained web gallery folder (index.html + photos) of the given photos (default: picks).",
         "inputSchema": obj(target.merging(["title": ["type": "string"], "destination": ["type": "string"]]) { a, _ in a })],
        ["name": "show_in_app", "description": "Navigate the R5 Sync window: nav='import' | 'c:best' | 'd:2026-12-12', open=path to view a photo.",
         "inputSchema": obj(["nav": ["type": "string"], "open": ["type": "string"]])],
    ]

    func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            let id = msg["id"]
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            guard id != nil else { continue }   // notifications need no reply
            switch method {
            case "initialize":
                reply(id, ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                           "capabilities": ["tools": [:]],
                           "serverInfo": ["name": "r5sync", "version": "2.0"],
                           "instructions": "R5 Sync imports photos from a Canon camera/card into a local library and helps cull and edit them. Paths are library-relative. Originals are never modified; edits and exports are new files. Check estimate_cost before paid AI actions and tell the user the cost."])
            case "ping": reply(id, [:])
            case "tools/list": reply(id, ["tools": Self.tools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                cli.ensureApp()
                let (content, isError) = call(name, args)
                reply(id, ["content": content, "isError": isError])
            default:
                send(["jsonrpc": "2.0", "id": id!, "error": ["code": -32601, "message": "Method not found: \(method)"]])
            }
        }
        exit(0)
    }

    private func reply(_ id: Any?, _ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result]) }

    private func send(_ obj: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) { print(s) }
    }

    private func text(_ o: Any) -> [[String: Any]] {
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return [["type": "text", "text": String(data: d, encoding: .utf8) ?? "{}"]]
    }

    private func q(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "" }

    private func call(_ name: String, _ a: [String: Any]) -> ([[String: Any]], Bool) {
        func post(_ path: String, _ body: [String: Any]) -> ([[String: Any]], Bool) {
            let (code, obj) = cli.request("POST", path, body: body)
            return (text(obj ?? ["error": "R5 Sync is not responding"]), code == 0 || code >= 400)
        }
        func get(_ path: String) -> ([[String: Any]], Bool) {
            guard let o = cli.get(path) else { return (text(["error": "R5 Sync is not responding"]), true) }
            return (text(o), false)
        }
        switch name {
        case "import_status": return get("/status")
        case "import_progress": return get("/progress")
        case "import_photos": return post("/sync", a)
        case "library_summary": return get("/library")
        case "find_photos":
            var parts = ["limit=\(a["limit"] as? Int ?? 100)"]
            if let f = a["folder"] as? String { parts.append("folder=\(q(f))") }
            if let f = a["filter"] as? String { parts.append("filter=\(f)") }
            if let s = a["query"] as? String, !s.isEmpty { parts.append("q=\(q(s))"); return get("/library/search?" + parts.joined(separator: "&")) }
            return get("/library/photos?" + parts.joined(separator: "&"))
        case "view_photos":
            guard let root = cli.get("/library")?["root"] as? String else { return (text(["error": "No library"]), true) }
            var out: [[String: Any]] = []
            for p in (a["paths"] as? [String] ?? []).prefix(8) {
                let isDerived = p.contains("/Edits/") || p.contains("/Exports/")
                let url = isDerived ? URL(fileURLWithPath: root).appendingPathComponent(p)
                                    : ThumbnailCache.previewURL(root: URL(fileURLWithPath: root), rel: p)
                guard let jpg = ClaudeClient.jpeg(from: url, maxPixel: 768) else { out.append(["type": "text", "text": "\(p): no preview"]); continue }
                out.append(["type": "text", "text": p])
                out.append(["type": "image", "data": jpg.base64EncodedString(), "mimeType": "image/jpeg"])
            }
            return (out, out.isEmpty)
        case "set_flag": return post("/library/flag", a)
        case "set_rating": return post("/library/rate", a)
        case "curate": return post("/library/curate", a)
        case "export_photos": return post("/library/export", a)
        case "ai_edit": return post("/library/edit", a)
        case "render_recipe": return post("/library/render", a)
        case "apply_recipe": return post("/library/apply-recipe", a)
        case "upload_google_photos": return post("/library/google-photos", a)
        case "find_person":
            _ = post("/library/person", a)
            Thread.sleep(forTimeInterval: 0.5)
            while (cli.get("/library")?["job"] as? [String: Any]) != nil { Thread.sleep(forTimeInterval: 1) }
            Thread.sleep(forTimeInterval: 0.5)
            return get("/library/person")
        case "estimate_cost": return post("/library/estimate", a)
        case "describe_photos": return post("/library/describe", a)
        case "list_presets":
            guard let o = cli.get("/ai") else { return (text(["error": "not responding"]), true) }
            return (text(["presets": o["presets"] ?? []]), false)
        case "show_in_app": return post("/ai/ui", a)
        case "card_problems": return get("/issues")
        case "retry_failed": return post("/retry", a)
        case "check_card": return post("/check", a)
        case "card_check_result": return get("/check" + ((a["source"] as? String).map { "?source=" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0) } ?? ""))
        case "list_shoots": return get("/library/shoots")
        case "name_shoots": return post("/library/shoots/name", a)
        case "rename_shoot": return post("/library/shoots/rename", a)
        case "review_progress": return get("/library/review" + ((a["folder"] as? String).map { "?folder=" + $0 } ?? ""))
        case "search_everywhere":
            let q = (a["query"] as? String ?? "").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            return get("/library/search?everywhere=1&limit=100&q=" + q)
        case "ai_edit_scene": return post("/library/edit-scene", a)
        case "enhance_photos": return post("/library/enhance", a)
        case "make_looks": return post("/library/variants", a)
        case "adopt_look": return post("/library/variants/adopt", a)
        case "ai_edit_sample": var b = a; b["sample"] = true; return post("/library/edit", b)
        case "pending_edits": return get("/library/edit/pending")
        case "approve_edits": return post("/library/edit/approve", a)
        case "make_gallery": var b = a; if b["paths"] == nil && b["folder"] == nil && b["filter"] == nil { b["filter"] = "picks" }; return post("/library/gallery", b)
        default: return (text(["error": "Unknown tool \(name)"]), true)
        }
    }
}
