import SwiftUI

/// Settings ▸ Diagnostics: each model, what it is for, whether it is ready, and which
/// part of the Mac runs it.
struct DiagnosticsTab: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Prefs
    @ObservedObject private var dictation = DictationController.shared.dictation
    @State private var health: HealthInfo?
    @State private var kokoro: BackendClient.EngineInfo?
    @State private var pocket: BackendClient.EngineInfo?
    @State private var access = Permissions.access
    @State private var live: ComputeCheck.Share?
    @State private var typing: ComputeCheck.Share?
    @State private var checking = false
    @State private var checkMissed = false

    var body: some View {
        Form {
            Section("Ears") {
                row(dictation.typingModel.name, "Types your text", typing?.label ?? "Neural Engine",
                    ears(ready: dictation.typingReady))
                row(dictation.engineChoice.liveModelName, "Shows words as you talk", live?.label ?? "Neural Engine",
                    ears(ready: dictation.liveReady))
                HStack {
                    Text(checkNote).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if checking { ProgressView().controlSize(.small) }
                    Button("Check this Mac") { check() }.disabled(checking || !dictation.liveReady || !dictation.typingReady || dictation.isListening)
                }
            }
            Section("Voice") {
                row("Kokoro", job("kokoro"), kokoroDevice, voice(kokoro))
                row("Pocket", job("pocket"), "CPU", voice(pocket))
                Text("Nothing to set here. Kokoro was slower when we tried the other chips, and Pocket is built for the CPU.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Checks") {
                status("Voice engine", state.backend.restarting ? "Restarting" : health == nil ? "Not answering" : "Running", ok: health != nil)
                if let e = state.backend.lastError { Text(e).font(.caption).foregroundStyle(.red) }
                status(Permissions.name, access == .all ? "Allowed" : access == .someApps ? "Only in chosen apps" : "Not allowed", ok: access == .all)
                LabeledContent("Last text read from", value: state.lastMethod.rawValue)
                Button("Open voice engine log") {
                    NSWorkspace.shared.open(FileManager.default.temporaryDirectory
                        .appending(path: "yap_backend.log"))
                }
            }
        }
        .formStyle(.grouped)
        // Kept current while the pane is open; `refresh` writes only what changed.
        .task { while !Task.isCancelled { await refresh(); try? await Task.sleep(for: .seconds(3)) } }
        .onChange(of: dictation.engineChoice) { live = nil; typing = nil; checkMissed = false }
    }

    // MARK: rows

    private enum Readiness: String {
        case ready = "Ready", loading = "Loading…", later = "Loads when needed"
        case missing = "Not installed", off = "Off", unknown = "No answer", restarting = "Restarting…"
        var color: Color {
            switch self { case .ready: .green; case .loading, .restarting: .orange; default: .secondary }
        }
    }

    private func row(_ name: String, _ job: String, _ device: String, _ readiness: Readiness) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(job).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Label(device, systemImage: device.hasPrefix("CPU") ? "cpu" : "bolt")
                .font(.callout.weight(.medium)).labelStyle(.titleAndIcon)
            StatusPill(text: readiness.rawValue, color: readiness.color)
                .frame(width: 138, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func status(_ name: String, _ text: String, ok: Bool) -> some View {
        LabeledContent(name) { StatusPill(text: text, color: ok ? .green : .orange) }
    }

    private func ears(ready: Bool) -> Readiness {
        if ready { return .ready }
        if dictation.state == .loadingModel || dictation.modelReady { return .loading }
        return prefs.dictationEnabled ? .later : .off
    }

    private func voice(_ e: BackendClient.EngineInfo?) -> Readiness {
        if state.backend.restarting { return .restarting }
        guard let e else { return .unknown }
        return !e.installed ? .missing : e.loaded ? .ready : .later
    }

    private func job(_ engine: String) -> String {
        prefs.engine == engine ? "Reads aloud, your current choice" : "Reads aloud when you choose it"
    }

    private var kokoroDevice: String {
        let core = health?.active_providers?.first?.hasPrefix("CoreML") ?? false
        return core ? "Core ML + CPU" : "CPU"
    }

    // MARK: work

    private var checkNote: String {
        if checking { return "Asking macOS. This can take half a minute." }
        if checkMissed { return "macOS could not say for every model. What you see without a percentage is what the model asks for." }
        if live != nil { return "The share of each model's main work that macOS gives that chip." }
        return "The Neural Engine is Apple's low-power AI chip. Check whether this Mac really uses it."
    }

    private func check() {
        let choice = dictation.engineChoice, model = dictation.typingModel
        checking = true
        Task {
            async let typed = ComputeCheck.run(model.encoder)
            async let shown = ComputeCheck.run(choice.liveEncoder, units: choice.liveUnits)
            let (t, l) = await (typed, shown)
            checking = false
            guard choice == dictation.engineChoice, model == dictation.typingModel else { return }
            typing = t; live = l; checkMissed = t == nil || l == nil
        }
    }

    private func refresh() async {
        let h = await state.backend.client.health()
        let e = h == nil ? (kokoro: nil, pocket: nil) : await state.backend.client.engines()
        guard !Task.isCancelled else { return }
        if h != health { health = h }
        if e.kokoro != kokoro { kokoro = e.kokoro }
        if e.pocket != pocket { pocket = e.pocket }
        if Permissions.access != access { access = Permissions.access }
    }
}
