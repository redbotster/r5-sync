import SwiftUI

/// "Enhance": the final restoration pass, on this Mac or in the cloud.
struct EnhanceSheet: View {
    @EnvironmentObject var library: LibraryEngine
    @Environment(\.dismiss) private var dismiss
    let targets: [String]
    @AppStorage("enhanceProvider", store: SyncEngine.defaults) private var provider = EnhanceOptions.Provider.mac.rawValue
    @AppStorage("enhanceStrength", store: SyncEngine.defaults) private var strength = EnhanceOptions.Strength.auto.rawValue
    @AppStorage("enhanceQuality", store: SyncEngine.defaults) private var quality = EnhanceOptions.Quality.best.rawValue
    @AppStorage("enhanceFaces", store: SyncEngine.defaults) private var faces = false
    @AppStorage("enhancePlan", store: SyncEngine.defaults) private var plan = true
    @AppStorage("enhanceCheck", store: SyncEngine.defaults) private var check = true
    @AppStorage("enhanceLook", store: SyncEngine.defaults) private var look = true
    @AppStorage("enhanceFromRAW", store: SyncEngine.defaults) private var fromRAW = false

    private var options: EnhanceOptions {
        var o = EnhanceOptions()
        o.provider = EnhanceOptions.Provider(rawValue: provider) ?? .mac
        o.strength = EnhanceOptions.Strength(rawValue: strength) ?? .auto
        o.quality = EnhanceOptions.Quality(rawValue: quality) ?? .best
        o.faces = faces
        o.plan = plan && ClaudeClient.isConfigured
        o.check = check && ClaudeClient.isConfigured
        o.look = look
        o.fromRAW = fromRAW
        return o
    }

    var body: some View {
        let o = options
        let est = library.enhanceEstimate(count: targets.count, options: o)
        VStack(alignment: .leading, spacing: 12) {
            Text("Enhance \(targets.count) photo\(targets.count == 1 ? "" : "s")").font(.title2.bold())
            Text("A final restoration pass: noise cleanup, gentle sharpening and optional face repair. Claude plans each photo, skips ones no tool can save (motion blur, missed focus), and checks the result before it's kept. New copies go to Edits/; originals are never touched.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Picker("Where", selection: $provider) {
                Text("On this Mac — free, private").tag(EnhanceOptions.Provider.mac.rawValue)
                Text("Cloud (Replicate) — faster, ≈ $0.01/photo").tag(EnhanceOptions.Provider.cloud.rawValue)
            }
            .pickerStyle(.radioGroup)
            if o.provider == .cloud && !CloudRestore.isConfigured {
                Label("Add a Replicate API token in Settings → AI → Enhance", systemImage: "key").foregroundStyle(.orange).font(.callout)
            }
            if o.provider == .cloud {
                Text("The photo is uploaded to Replicate, restored from 2048 px back to full size (smoother, less true fine detail than on this Mac).")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Picker("Noise cleanup", selection: $strength) {
                Text("Auto (Claude decides)").tag(EnhanceOptions.Strength.auto.rawValue)
                Text("Light").tag(EnhanceOptions.Strength.light.rawValue)
                Text("Medium").tag(EnhanceOptions.Strength.medium.rawValue)
                Text("Strong").tag(EnhanceOptions.Strength.strong.rawValue)
            }
            .frame(width: 320)
            if o.provider == .mac {
                Picker("Quality", selection: $quality) {
                    Text("Best (full resolution)").tag(EnhanceOptions.Quality.best.rawValue)
                    Text("Fast (≈4× quicker, a little softer)").tag(EnhanceOptions.Quality.fast.rawValue)
                }
                .frame(width: 380)
            }
            Toggle("Repair faces", isOn: $faces)
                .help("GFPGAN restores small or soft faces; large sharp faces are left alone. The face model is for personal, non-commercial use.")
            Toggle("Claude plans each photo (strength, faces, skip the hopeless ones)", isOn: $plan).disabled(!ClaudeClient.isConfigured)
            Toggle("Apply Claude's tone and color fixes", isOn: $look).disabled(!plan || !ClaudeClient.isConfigured)
            Toggle("Claude checks the result (softens or rejects overdone ones)", isOn: $check).disabled(!ClaudeClient.isConfigured)
            Toggle("Start from the RAW instead of the camera's JPEG (more highlight room, colors can differ)", isOn: $fromRAW)

            Divider()
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    let mins = est.secondsEach * Double(targets.count) / 60
                    Text(mins < 1 ? "About \(Int(est.secondsEach * Double(targets.count))) s"
                                  : String(format: "About %.0f min%@", mins, o.provider == .mac ? " on this Mac" : ""))
                    Text(String(format: "≈ $%.2f%@", est.usd, o.plan || o.check ? " (Claude plan/check)" : ""))
                    if est.downloadBytes > 0 {
                        Text("First use downloads the models (\(ByteCountFormatter.string(fromByteCount: Int64(est.downloadBytes), countStyle: .file)))")
                    }
                    if !ClaudeClient.isConfigured { Text("No Claude key: runs without the plan and check").foregroundStyle(.orange) }
                }
                .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Enhance \(targets.count) photo\(targets.count == 1 ? "" : "s")") {
                    let t = targets
                    Task { await library.enhance(rels: t, options: o) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(targets.isEmpty || library.busy || (o.provider == .cloud && !CloudRestore.isConfigured))
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

/// Settings → AI → Enhance: models on this Mac and the cloud token.
struct EnhanceSettingsSection: View {
    @State private var token = ""
    @State private var status = ""
    @State private var model = CloudRestore.model
    @State private var installed = RestoreModels.shared.installed
    @State private var busy = false

    var body: some View {
        Section("Enhance (restoration)") {
            LabeledContent("Models on this Mac") {
                Text(installed.isEmpty ? "Not downloaded (≈ 80 MB, fetched on first use)"
                     : "\(installed.count) installed · \(ByteCountFormatter.string(fromByteCount: RestoreModels.shared.bytesOnDisk, countStyle: .file))")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(busy ? "Downloading…" : "Download now") {
                    busy = true
                    Task {
                        do { try await RestoreModels.shared.ensure(RestoreModels.catalog.keys.sorted()) { _ in } ; status = "Models ready." }
                        catch { status = error.localizedDescription }
                        installed = RestoreModels.shared.installed; busy = false
                    }
                }.disabled(busy || installed.count == RestoreModels.catalog.count)
                Button("Remove") { RestoreModels.shared.remove(); installed = [] }.disabled(installed.isEmpty)
                Text("Real-ESRGAN (BSD-3) and GFPGAN (Apache-2.0; face model: non-commercial use).").font(.caption).foregroundStyle(.secondary)
            }
            SecureField("Replicate API token (stored in your Keychain)", text: $token)
            HStack {
                Button("Save token") {
                    status = CloudRestore.setToken(token.isEmpty ? nil : token) ? (token.isEmpty ? "Removed." : "Saved.") : "Couldn't save to Keychain."
                    token = ""
                }
                Text(CloudRestore.isConfigured ? "✓ Cloud enhance is configured" : "Cloud not configured")
                    .foregroundStyle(CloudRestore.isConfigured ? .green : .secondary)
                Text(status).foregroundStyle(.secondary)
            }
            TextField("Cloud model (Replicate owner/name)", text: $model)
                .onSubmit { SyncEngine.defaults.set(model, forKey: "cloudRestoreModel") }
            Text("Get a token at replicate.com → Account → API tokens. REPLICATE_API_TOKEN also works. Photos sent to the cloud leave this Mac.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
