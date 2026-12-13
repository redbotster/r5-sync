import Foundation

/// A named editing style: plain-language instructions, optionally anchored to a reference photo.
struct StylePreset: Codable, Identifiable, Equatable {
    var name: String
    var instruction: String
    var referencePath: String?   // library-relative path of a photo whose look to match
    var builtIn = false
    var recipe: EditRecipe? = nil // a saved look (from the variants gallery): applied directly, free, no Claude call
    var id: String { name }
}

/// User-editable AI behavior: model, prompts and styles. Stored in the shared defaults, so the app,
/// the CLI and the HTTP API all see the same configuration.
@MainActor enum AISettings {
    static let builtInPresets: [StylePreset] = [
        .init(name: "Natural pro", instruction: "Develop like a professional: accurate white balance, balanced exposure, recovered highlights, open shadows, gentle contrast, natural color.", builtIn: true),
        .init(name: "Bright & airy", instruction: "Bright and airy: lift exposure and shadows, soft contrast, slightly warm, clean whites, restrained saturation.", builtIn: true),
        .init(name: "Moody & dramatic", instruction: "Moody and dramatic: deeper blacks, stronger contrast, controlled highlights, slightly cooler, rich but not garish color, subtle vignette.", builtIn: true),
        .init(name: "Warm film", instruction: "Warm film look: warmer white balance, softer contrast with lifted blacks, a little less saturation but more vibrance, gentle fade.", builtIn: true),
        .init(name: "Black & white", instruction: "Classic black and white: saturation −100, punchy contrast, deep blacks, bright whites, some clarity.", builtIn: true),
        .init(name: "Stage / concert light", instruction: "Stage lighting: tame the strong colored light so skin looks natural, recover highlights on faces and costumes, reduce noise, keep the atmosphere of the show.", builtIn: true),
        .init(name: "Social crop 4:5", instruction: "Develop naturally, then crop to a 4:5 portrait aspect ratio framed around the main subject for Instagram.", builtIn: true),
    ]

    static var customPresets: [StylePreset] {
        get {
            guard let d = SyncEngine.defaults.data(forKey: "aiPresets") else { return [] }
            return (try? JSONDecoder().decode([StylePreset].self, from: d)) ?? []
        }
        set { SyncEngine.defaults.set(try? JSONEncoder().encode(newValue), forKey: "aiPresets") }
    }

    static var allPresets: [StylePreset] { builtInPresets + customPresets }

    static func preset(named name: String) -> StylePreset? {
        allPresets.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func savePreset(_ p: StylePreset) {
        var list = customPresets.filter { $0.name.caseInsensitiveCompare(p.name) != .orderedSame }
        var copy = p; copy.builtIn = false
        list.append(copy)
        customPresets = list
    }

    static func deletePreset(_ name: String) {
        customPresets = customPresets.filter { $0.name.caseInsensitiveCompare(name) != .orderedSame }
    }

    // Editable system prompts (empty = built-in default).
    static func prompt(_ key: String, default def: String) -> String {
        let v = SyncEngine.defaults.string(forKey: "aiPrompt." + key) ?? ""
        return v.isEmpty ? def : v
    }
    static func setPrompt(_ key: String, _ value: String?) {
        SyncEngine.defaults.set(value, forKey: "aiPrompt." + key)
    }

    /// Extra guidance appended to every AI request (e.g. "I shoot youth figure skating; skin tones matter most").
    static var houseStyle: String {
        get { SyncEngine.defaults.string(forKey: "aiHouseStyle") ?? "" }
        set { SyncEngine.defaults.set(newValue, forKey: "aiHouseStyle") }
    }

    static var json: [String: Any] {
        ["model": ClaudeClient.model, "small_model": ClaudeClient.smallModel, "spend": Spend.json,
         "models": ClaudeClient.models.map { ["id": $0.0, "name": $0.1] },
         "configured": ClaudeClient.isConfigured, "house_style": houseStyle,
         "presets": allPresets.map { ["name": $0.name, "instruction": $0.instruction,
                                      "reference": $0.referencePath.map { $0 as Any } ?? NSNull(), "built_in": $0.builtIn] as [String: Any] },
         "prompts": ["edit": prompt("edit", default: LibraryEngine.editSystem),
                     "curate": prompt("curate", default: LibraryEngine.curateSystem),
                     "assistant": prompt("assistant", default: LibraryAssistant.defaultSystem)]]
    }
}
