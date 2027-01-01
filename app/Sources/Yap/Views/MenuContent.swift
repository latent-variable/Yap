import SwiftUI

/// The two halves of Yap: ears (dictation) first — used most often — then
/// voice (text-to-speech). Persisted so the popover reopens where you left it.
enum MenuTab: String { case ears, voice }

/// The menu-bar popover. Every block here has a size that does not depend on
/// timing or on a scroll position: `.menuBarExtraStyle(.window)` sizes the
/// popover to this content, and a size that never settles turns into a
/// self-sustaining layout loop (AGENTS.md, "Menu-bar UI"). No ScrollView, no
/// text selection, no timers.
@MainActor
struct MenuContent: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Prefs
    @ObservedObject private var dictation = DictationController.shared.dictation
    @Environment(\.openSettings) private var openSettings
    // @AppStorage binds directly to the RawRepresentable enum — no separate raw
    // string + computed property needed.
    @AppStorage("menuTab") private var tab = MenuTab.ears

    static let width: CGFloat = 320

    /// The setup pill replaces the status pill, so it may only show when no
    /// engine can speak. Kokoro alone is the wrong test: with Pocket installed
    /// and Kokoro deleted on purpose, Yap works and must show its real status.
    static func showsSetupPill(modelsPresent: Bool, hdInstalled: Bool, preparing: Bool) -> Bool {
        !modelsPresent && !hdInstalled && !preparing
    }

    /// Open Settings and force it to the front, even when the app is an
    /// accessory (no dock icon) and the window is already buried behind others.
    private func showSettings() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            for window in NSApp.windows where window.styleMask.contains(.titled) {
                window.collectionBehavior.insert(.moveToActiveSpace)
                window.makeKeyAndOrderFront(nil)
                window.orderFrontRegardless()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if let update = state.availableUpdate {
                updateBanner(update)
            }

            if !state.axTrusted && prefs.readSource == .selection {
                permissionBanner
            }

            PillSwitch(selection: $tab, options: [
                (MenuTab.ears, "Ears", "mic.fill"),
                (MenuTab.voice, "Voice", "speaker.wave.2.fill"),
            ])

            Group {
                if tab == .ears { EarsSection() } else { voiceSection }
            }

            Divider()
            footer
        }
        .padding(16)
        .frame(width: Self.width)
        .tint(Brand.accent)
        .onAppear { state.refreshHD() }   // pick up newly added HD voices
    }

    // MARK: Header + footer

    private var header: some View {
        HStack(spacing: 10) {
            BrandMark(size: 36, motion: motion)
            VStack(alignment: .leading, spacing: 0) {
                Text("Yap").font(Brand.title(17, .bold))
                Text("Voice & ears, all local")
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).fixedSize()
            }
            Spacer(minLength: 6)
            if Self.showsSetupPill(modelsPresent: state.modelsPresent,
                                   hdInstalled: state.hdInstalled,
                                   preparing: state.preparing) {
                Button {
                    // Land on the pane with the Download button, not the last one used.
                    UserDefaults.standard.set(SettingsTab.models.rawValue, forKey: "settingsPane")
                    showSettings()
                } label: {
                    StatusPill(text: state.kokoroDownloading ? "Getting voice" : "Set up",
                               color: .orange, busy: state.kokoroDownloading)
                }
                .buttonStyle(.plain)
                .help(state.kokoroDownloading
                      ? "Downloading the Kokoro voice. Progress is in Settings ▸ Models"
                      : "Models not installed. Open Settings ▸ Models")
            } else {
                StatusPill(text: statusText, color: statusColor, busy: busy)
                    .frame(maxWidth: 140, alignment: .trailing)
            }
        }
    }

    /// One status for the whole app: dictation outranks reading, because a
    /// live mic is the thing you most need to see.
    private var statusText: String {
        switch dictation.state {
        case .listening:    return "Listening"
        case .finishing:    return "Finishing"
        case .transcribing: return "Transcribing"
        case .loadingModel: return "Loading ears"
        case .error:        return "Dictation error"
        case .idle:         break
        }
        if state.preparing { return state.preparingDetail }
        switch state.status {
        case .idle:         return "Ready"
        case .loadingModel: return "Loading voice"
        case .capturing:    return "Capturing"
        case .reading:      return "Reading"
        case .paused:       return "Paused"
        case .error:        return "Error"
        }
    }

    private var statusColor: Color {
        switch dictation.state {
        case .listening, .finishing, .transcribing: return Brand.accent
        case .loadingModel: return .orange
        case .error:        return .red
        case .idle:         break
        }
        if state.preparing { return .orange }
        switch state.status {
        case .idle:                  return .green
        case .reading, .capturing:   return Brand.accent
        case .paused, .loadingModel: return .orange
        case .error:                 return .red
        }
    }

    private var motion: MarkMotion {
        if dictation.state == .listening { return .hearing }
        return state.status == .reading ? .speaking : .still
    }

    private var busy: Bool {
        dictation.state == .listening || dictation.state == .transcribing
            || dictation.state == .finishing || state.status == .reading || state.preparing
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button { showSettings() } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            Spacer()
            Text("v\(UpdateChecker.currentVersion)")
                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
            Button { NSApp.terminate(nil) } label: {
                Image(systemName: "power")
            }
            .buttonStyle(GhostIconButtonStyle(size: 24))
            .help("Quit Yap")
            .accessibilityLabel("Quit Yap")
        }
        .font(.callout)
        .padding(.top, 2)
    }

    // MARK: Voice (text-to-speech)

    private var reading: Bool { state.status == .reading || state.status == .paused }

    private var voiceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Who is speaking, and the big button.
            HStack(spacing: 12) {
                Button {
                    if reading { state.togglePlayPause() } else { state.triggerRead(forced: true) }
                } label: {
                    Image(systemName: state.status == .reading ? "pause.fill" : "play.fill")
                        .offset(x: state.status == .reading ? 0 : 2)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(OrbButtonStyle())
                .accessibilityLabel(state.status == .reading ? "Pause"
                                    : state.status == .paused ? "Resume" : "Read selection")
                .help(reading ? "Pause or resume" : "Read the selected text, or the clipboard if nothing is selected")

                VStack(alignment: .leading, spacing: 5) {
                    Text(voiceHeadline).font(Brand.title(15)).lineLimit(1)
                    HStack(spacing: 6) {
                        Text("Select text, press").font(.caption).foregroundStyle(.secondary)
                        ShortcutChip(combo: prefs.hotKey)
                    }
                }
                Spacer(minLength: 0)
                if reading {
                    Button { state.stop() } label: { Image(systemName: "stop.fill") }
                        .buttonStyle(GhostIconButtonStyle())
                        .help("Stop reading")
                        .accessibilityLabel("Stop reading")
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    VoiceMenuButton(voices: state.combinedVoices, selectionId: state.currentVoiceId,
                                    engine: prefs.engine, pocketAvailable: state.hdInstalled,
                                    onSelectEngine: { state.selectEngine($0) }) {
                        state.selectVoice($0)
                    }
                    Button { state.testVoice() } label: {
                        Image(systemName: "speaker.wave.2.fill")
                    }
                    .buttonStyle(GhostIconButtonStyle())
                    .help("Test voice")
                    .accessibilityLabel("Test voice")
                }

                HStack(spacing: 8) {
                    Image(systemName: "hare.fill").font(.caption).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    // Rounded here, not with `step:`, which draws a row of ticks.
                    Slider(value: Binding(get: { prefs.speed },
                                          set: { prefs.speed = ($0 * 20).rounded() / 20 }), in: 0.5...2.0)
                        .controlSize(.small)
                        .accessibilityLabel("Speed")
                    Text(String(format: "%.2f×", prefs.speed))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .frame(width: 40, alignment: .trailing)
                }
            }

            Divider()

            if state.lastCleaned.isEmpty {
                FirstTime(half: .voice, text: "Highlight text in any app and Yap reads it aloud.")
            } else {
                LastResultCard(title: "Last read", text: state.lastCleaned) {
                    if state.lastMethod != .none {
                        Text("via \(state.lastMethod.rawValue)")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    CopyButton(text: state.lastCleaned)
                    Button { state.exportWAV() } label: {
                        Label("WAV", systemImage: "square.and.arrow.down").font(.caption2)
                    }.buttonStyle(.borderless).help("Export spoken audio")
                }
            }
        }
    }

    private var voiceHeadline: String {
        switch state.status {
        case .reading:   return "Reading aloud"
        case .paused:    return "Paused"
        case .capturing: return "Grabbing text…"
        default:         return state.preparing ? "Warming up…" : "Read anything"
        }
    }

    // MARK: Banners

    /// Shown when a newer release exists. Yap installs via Homebrew or a DMG, so
    /// there's no in-app installer — the button opens the release page (notes +
    /// download); brew users just `brew upgrade`.
    private func updateBanner(_ update: UpdateChecker.Release) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Update available — \(update.version)", systemImage: "arrow.down.circle.fill")
                .font(.caption.bold()).foregroundStyle(Brand.accent)
            Text("You're on \(UpdateChecker.currentVersion). Update with “brew upgrade yap”, or download the new release.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Release notes & download") { NSWorkspace.shared.open(update.url) }
                .buttonStyle(CapsuleButtonStyle())
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Yap needs permission to read selected text", systemImage: "lock.shield")
                .font(.caption.bold()).foregroundStyle(.orange)
            Text("macOS will warn that Yap can control your whole Mac. Yap uses this only to copy what you select, paste what you dictate and notice your shortcut, all on this Mac.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("In Settings: \(Permissions.steps) Or use the clipboard: copy first, then press the shortcut. That needs no permission if your shortcut has a letter in it.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open Settings") { Permissions.requestAX(); Permissions.openAXSettings() }
                    .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
                Button("Use Clipboard") { prefs.readSource = .clipboard }
                    .controlSize(.small)
                Button("Why?") { NSWorkspace.shared.open(Permissions.whyURL) }
                    .controlSize(.small).help("Why macOS warns you about Yap")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Shared pieces

/// Key-combo keycaps used wherever a shortcut is shown in the menu.
struct ShortcutChip: View {
    let combo: HotKeyCombo
    var body: some View {
        Text(KeyName.describe(combo))
            .font(.system(size: 12, weight: .semibold)).tracking(1)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityLabel("Shortcut \(KeyName.describe(combo))")
    }
}

/// One-click copy with a brief "Copied" checkmark — no menu, no expand.
struct CopyButton: View {
    let text: String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.caption2)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .help("Copy to clipboard")
    }
}

/// Compact card showing the most recent result with inline actions — replaces
/// the old disclosure dropdown so copying is a single click.
struct LastResultCard<Actions: View>: View {
    let title: String
    let text: String
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            // Fixed-height, line-limited, truncated — NOT a ScrollView. A
            // ScrollView here (plus .textSelection) made the MenuBarExtra(.window)
            // content renegotiate its size on every display cycle, so CoreAnimation
            // relaid the whole menu back-to-back forever: a self-sustaining
            // MenuBarExtraLayout loop that pinned the main thread (~continuous CPU)
            // and made every menu-bar click lag. A deterministic size lets layout
            // converge. The full text is one click away via the Copy button in
            // `actions`, so losing in-card scroll/selection costs little.
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(3)
                .truncationMode(.tail)
                .frame(height: 54, alignment: .top)
                .clipped()
            HStack(spacing: 10) {
                actions()
            }
        }
    }
}

/// Where the last result will be, before there is one: what this half does.
struct FirstTime: View {
    let half: MenuTab
    let text: String
    var body: some View {
        HStack(spacing: 14) {
            FlowPicture(half: half)
            Text(text).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Ears (dictation)

/// Dictation controls: toggle, live state, engine picker, one-click last result.
/// @MainActor so its @ObservedObject main-actor singletons initialize cleanly
/// under strict concurrency.
@MainActor
struct EarsSection: View {
    @ObservedObject private var controller = DictationController.shared
    @ObservedObject private var dictation = DictationController.shared.dictation
    @ObservedObject private var prefs = Prefs.shared

    private var listening: Bool { dictation.state == .listening }
    private var working: Bool {
        dictation.state == .loadingModel || dictation.state == .finishing || dictation.state == .transcribing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { controller.toggle() } label: {
                    Image(systemName: listening ? "stop.fill" : "mic.fill")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(OrbButtonStyle())
                .accessibilityLabel(listening ? "Stop and insert" : "Dictate")
                .help("Dictate — press, speak, press again to insert")

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(headline).font(Brand.title(15)).lineLimit(1)
                        if working {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    if case .error(let message) = dictation.state {
                        // The reason, not just "it failed": one line, full text on hover.
                        Text(message)
                            .font(.caption).foregroundStyle(.red)
                            .lineLimit(1).truncationMode(.tail)
                            .help(message)
                    } else {
                        HStack(spacing: 6) {
                            Text(listening ? "Press again to insert" : "Press, talk, press again")
                                .font(.caption).foregroundStyle(.secondary)
                            ShortcutChip(combo: prefs.dictationHotKey)
                        }
                    }
                }
                Spacer(minLength: 0)
            }

            Divider()

            HStack {
                Label("Language", systemImage: "globe")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Picker("Language", selection: Binding(
                    get: { dictation.engineChoice },
                    set: { choice in dictation.requestLoad(choice) }
                )) {
                    ForEach(Dictation.EngineChoice.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(nil)
                .fixedSize()
                .disabled(listening || working)
            }

            Divider()

            if dictation.lastFinal.isEmpty {
                FirstTime(half: .ears, text: "Say it, and Yap types it where your cursor is.")
            } else {
                LastResultCard(title: "Last dictation", text: dictation.lastFinal) {
                    Spacer()
                    CopyButton(text: dictation.lastFinal)
                    Button { TextInsert.insertAtCursor(dictation.lastFinal) } label: {
                        Label("Insert", systemImage: "text.cursor").font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .help("Paste at the current cursor")
                }
            }
        }
    }

    private var headline: String {
        switch dictation.state {
        case .listening:    return "Listening…"
        case .loadingModel: return "Loading model…"
        case .finishing:    return "Finishing…"
        case .transcribing: return "Transcribing…"
        case .error:        return "Try again"
        case .idle:         return "Dictate anywhere"
        }
    }
}
