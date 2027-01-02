import AppKit
import Combine
import SwiftUI

enum Status: Equatable {
    case idle, loadingModel, capturing, reading, paused, error(String)

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .loadingModel: return "Loading model…"
        case .capturing: return "Capturing…"
        case .reading: return "Reading"
        case .paused: return "Paused"
        case .error(let m): return "Error: \(m)"
        }
    }
    /// The menu-bar icon: the mark at rest, a wave while speaking.
    var menuBarImage: Image {
        switch self {
        case .idle: return Image(nsImage: MenuBarIcon.image(.rest))
        case .reading: return Image(nsImage: MenuBarIcon.image(.wave))
        case .paused: return Image(nsImage: MenuBarIcon.image(.paused))
        case .loadingModel: return Image(systemName: "arrow.down.circle")
        case .capturing: return Image(systemName: "text.viewfinder")
        case .error: return Image(systemName: "exclamationmark.triangle.fill")
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var status: Status = .idle
    @Published var voices: [VoiceInfo] = []
    @Published var lastCaptured: String = ""
    @Published var lastCleaned: String = ""
    @Published var lastMethod: Capture.Method = .none
    @Published var modelsPresent = false
    @Published var deletingKokoro = false   // delete in flight — block re-trigger/download
    @Published var deletingHD = false
    @Published var installingHD = false     // HD install in flight — block concurrent installs
    @Published var axTrusted = Permissions.axTrusted
    @Published var hdVoices: [VoiceInfo] = []
    @Published var hdInstalled = false
    @Published var preparing = false   // synth requested, first audio not yet playing
    @Published var kokoroDownloading = false   // mirrors downloader.downloading, without its progress ticks
    @Published var preparingDetail = "Preparing voice…"
    // Update awareness (see UpdateChecker). availableUpdate is non-nil only when a
    // strictly newer release exists; checkedForUpdate flips true after any check
    // completes so Settings can say "up to date" vs "not checked yet".
    @Published var availableUpdate: UpdateChecker.Release?
    @Published var checkingForUpdate = false
    @Published var checkedForUpdate = false   // a check completed successfully at least once
    @Published var checkFailed = false        // last check couldn't reach GitHub (offline etc.)
    private var hdWarm = false          // HD model loaded since backend start

    /// The voice id for the currently selected engine.
    var activeVoice: String { prefs.engine == "pocket" ? prefs.hdVoice : prefs.voice }

    /// One id space across engines for the unified voice picker.
    var currentVoiceId: String { "\(prefs.engine):\(activeVoice)" }

    /// Kokoro voices (grouped by language) + Pocket voices (catalog + cloned, in
    /// their own server-labelled sections), as one list. Pocket voices appear
    /// only once the Pocket engine is installed.
    var combinedVoices: [EngineVoice] {
        var out: [EngineVoice] = voices.map {
            EngineVoice(engine: "kokoro", voiceId: $0.id, label: $0.shortName, section: $0.lang_label)
        }
        if hdInstalled { out += AppState.pocketVoices(hdVoices, cloningReady: cloningReady) }
        return out
    }

    /// The Pocket half of the unified picker list.
    ///
    /// A cloned voice is only speakable while cloning is actually loaded, so it is
    /// marked unavailable rather than dropped — the picker locks the row and names
    /// the reason. Offering it as a live choice is what made a dead selection look
    /// like a crash: the pick 403s on the next read and `refreshHD` demotes it back
    /// to a catalog voice, so the voice simply refused to stick with nothing said.
    /// (Seen for real when a macOS update evicted the gated weights from the HF
    /// cache. It cannot happen the same way now that Yap fetches and verifies
    /// the weights itself, but cloning can still be simply not installed yet.)
    ///
    /// Pure + static so `--selftest` can exercise it headlessly.
    nonisolated static func pocketVoices(_ vs: [VoiceInfo], cloningReady: Bool) -> [EngineVoice] {
        vs.map {
            EngineVoice(engine: "pocket", voiceId: $0.id, label: $0.id,
                        section: $0.section ?? "Pocket Voices",
                        available: $0.needs_cloning != true || cloningReady)
        }
    }

    /// Pick a voice from the unified list — sets the engine and its voice.
    ///
    /// Refuses an unavailable voice outright. The picker already locks those rows;
    /// this is the belt-and-braces half, so no other call path can park the app on
    /// a selection the backend will 403 and `refreshHD` will silently demote.
    func selectVoice(_ v: EngineVoice) {
        guard v.available else { return }
        prefs.engine = v.engine
        if v.engine == "pocket" { prefs.hdVoice = v.voiceId } else { prefs.voice = v.voiceId }
    }

    /// Switch the active engine (the picker's segment toggle). Mutually exclusive
    /// — exactly one engine is active. Ensures the engine has a usable voice
    /// selected (Pocket defaults to a catalog voice). Switching to Pocket warms it
    /// via the prefs.$engine subscriber.
    func selectEngine(_ e: String) {
        guard e != prefs.engine else { return }
        if e == "pocket", prefs.hdVoice.isEmpty, let v = defaultPocketVoiceId {
            prefs.hdVoice = v
        }
        prefs.engine = e
    }

    /// The voice a first-time Pocket switch lands on. Prefer **Eve** (catalog,
    /// en) — the nicest-sounding default — then any other usable catalog voice,
    /// then whatever's first. Never a cloned ref (403s unless cloning is loaded).
    nonisolated static let preferredPocketVoice = "eve"
    var defaultPocketVoiceId: String? {
        Self.defaultPocketVoice(in: hdVoices)
    }

    nonisolated static func defaultPocketVoice(in vs: [VoiceInfo]) -> String? {
        vs.first(where: { $0.id == preferredPocketVoice && $0.needs_cloning != true })?.id
            ?? vs.first(where: { $0.needs_cloning != true })?.id
            ?? vs.first?.id
    }

    /// Where the Pocket selection lands once the voice `id` is deleted. A deleted
    /// voice that was selected must not stay selected: its file is gone, so every
    /// read off it is a 400. It moves to the catalog default, excluding `id`, or to
    /// "" when nothing else is left (`refreshHD()` then leaves it for the user).
    /// Any other selection is kept as it is.
    nonisolated static func selection(afterDeleting id: String, current: String, voices: [VoiceInfo]) -> String {
        guard current == id else { return current }
        return defaultPocketVoice(in: voices.filter { $0.id != id }) ?? ""
    }

    let prefs = Prefs.shared
    /// Probe-only (`--apitest`): run against a backend of the probe's own, on a
    /// spare port, so a probe never touches the one the running app owns. Set
    /// before first use of `shared`.
    static var probeBackendPort: Int?
    let backend = BackendManager(port: AppState.probeBackendPort ?? 8766)
    let audio = AudioPlayer()
    let hotkey = HotKeyManager()
    /// Owned here (not in the Settings view) so a Kokoro download keeps running
    /// even if the user closes the Settings window mid-download.
    let downloader: ModelDownloader

    private var generation = 0   // cancels stale streams

    /// Supersede whatever is reading or about to. Every path that starts or stops
    /// a read goes through here, so the agent API's tickets (`activeSpeakID`) and
    /// its waiting-line are settled in one place rather than at each call site.
    /// `keepQueue` is for the line advancing itself: starting the next item must
    /// not discard the ones behind it.
    private func bumpGeneration(keepQueue: Bool = false) {
        finishSpeak(activeSpeakID, .stopped)
        if !keepQueue { clearSpeakQueue() }
        generation += 1
        ahead?.cancel()   // a read goes before anything made ahead
        sending?.cancel()   // and before anything made to be sent back
    }

    /// Speech being made for a program that wants the sound itself.
    private var sending: Task<Void, Error>?

    /// What one such program asked for, checked.
    struct SoundRequest {
        var raw: String
        var cleaned: String
        var params: ReadParams
    }

    func soundRequest(_ raw: String, options: SpeakOptions) -> Result<SoundRequest, APIError> {
        Self.resolveRead(options, combined: combinedVoices, hdInstalled: hdInstalled,
                         prefsEngine: prefs.engine, prefsVoice: prefs.voice,
                         prefsHDVoice: prefs.hdVoice, prefsSpeed: prefs.speed).flatMap { params in
            let cleaned = self.cleaned(raw, options)
            guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(APIError(400, "empty_text", "Nothing left to say after cleanup."))
            }
            return .success(SoundRequest(raw: raw, cleaned: cleaned, params: params))
        }
    }

    /// Make the speech of `asked` and hand it to `write` (`SpeechSound`). It never touches
    /// the player, the status, the settings or History, and the person at the Mac goes
    /// first: a read or a dictation ends it. `voice`: a test brings its own.
    func synthesize(_ asked: SoundRequest, dictation: @escaping @MainActor () -> Dictation.State,
                    voice: SpeechSound.Voice? = nil, write: @escaping @Sendable (Data) async -> Bool) async {
        func refusal() -> String? {
            // An old dictation error is nobody dictating. Somebody waits for this speech and
            // nothing of it is held, so neither a busy memory nor an engine that is down
            // refuses it: it is started, as for a read.
            var ears = dictation()
            if case .error = ears { ears = .idle }
            return SpeechAhead.refusal(.init(voice: status, waiting: speakQueue.count, dictation: ears, backendReady: true,
                                             changingModels: deletingKokoro || deletingHD, pressure: 1))
        }
        let p = asked.params, pitch = p.pitch ?? prefs.pitch / 100, pauses = prefs.pauseScale, backend = self.backend
        let engine: SpeechSound.Voice = voice ?? { onMark, onChunk, goOn in
            try await backend.startIfNeeded()
            try Task.checkCancellation()
            try await backend.client.streamPCM(text: asked.cleaned, voice: p.voice, speed: 1, pauseScale: pauses, engine: p.engine,
                                               pitch: pitch, awaitCapacity: goOn, onMark: onMark, onChunk: onChunk)
        }
        var mine: Task<Void, Error>?
        let sentences = SpeechAhead.Counter(), began = ProcessInfo.processInfo.systemUptime
        let stopped = await SpeechSound.answer(sent: asked.raw, cleaned: asked.cleaned, semitones: pitch, voice: engine,
                                               made: sentences, refusal: refusal, started: {
            sending?.cancel()   // one at a time, and the newest is the one that is wanted
            ahead?.cancel()     // nobody waits for that one yet
            sending = $0
            mine = $0
        }, replaced: { sending != $0 }, write: write)
        if sending == mine { sending = nil }
        // How much and how long, never what.
        let made = sentences.made
        Log.write(String(format: "speech sent back: %d sentences, %.1f s, in %.1f s%@", made.sentences, made.seconds,
                         ProcessInfo.processInfo.systemUptime - began, stopped.map { " (stopped: \($0))" } ?? ""))
    }

    /// Speech being made for a read nobody asked for yet.
    private var ahead: Task<Void, Error>?

    /// Make the speech of `raw` ahead, as `speak` would read it, and return when that is
    /// done or was stopped. It plays nothing, and History never sees it. `dictation`: what
    /// the ears are doing.
    func prepare(_ raw: String, options: SpeakOptions, dictation: @escaping @MainActor () -> Dictation.State) async
        -> Result<(stopped: String?, made: SpeechAhead.Made), APIError> {
        func refusal() -> String? {
            if sending != nil { return "speaking" }   // somebody waits for that one
            return SpeechAhead.refusal(.init(voice: status, waiting: speakQueue.count, dictation: dictation(),
                                             backendReady: backend.ready, changingModels: deletingKokoro || deletingHD,
                                             pressure: SpeechAhead.memoryPressure()))
        }
        if let why = refusal() { return .success((why, .init())) }
        let params: ReadParams, cleaned: String
        switch soundRequest(raw, options: options) {
        case .failure(let e): return .failure(e)
        case .success(let asked): (params, cleaned) = (asked.params, asked.cleaned)
        }
        ahead?.cancel()   // one at a time, and the newest is the one that is wanted
        let client = backend.client, pitch = params.pitch ?? prefs.pitch / 100
        let sentences = SpeechAhead.Counter(), began = ProcessInfo.processInfo.systemUptime
        do {
            let stopped = try await SpeechAhead.run(refusal: refusal, make: {
                try await client.prepare(text: cleaned, voice: params.voice, engine: params.engine, pitch: pitch, onSentence: sentences.add)
            }, started: { ahead = $0 }, replaced: { ahead != $0 })
            let made = sentences.made
            // How much and how long, never what.
            Log.write(String(format: "speech made ahead: %d sentences, %.1f s, in %.1f s%@", made.sentences, made.seconds,
                             ProcessInfo.processInfo.systemUptime - began, stopped.map { " (stopped: \($0))" } ?? ""))
            return .success((stopped, made))
        } catch {
            return .failure(APIError(503, "prepare_failed", "The speech could not be made ahead: \(error.localizedDescription)"))
        }
    }

    private func cleaned(_ raw: String, _ options: SpeakOptions) -> String {
        options.clean ? cleanedText(raw) : Preprocess.normalizeLineEndings(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: agent API speaking (see AgentAPI.swift, docs/AGENT-API.md)

    /// What one agent request asked for, before it is checked against what exists.
    struct SpeakOptions: Equatable {
        var engine: String?
        var voice: String?
        var speed: Double?
        var pitch: Double?
        var effect: VoiceEffect?
        var clean = true
        /// Follow which word is being heard (`heardWord`).
        var words = false
    }

    /// What one read actually uses.
    struct ReadParams: Equatable {
        var engine: String
        var voice: String
        var speed: Double
        /// Semitones; nil is the user's own pitch setting.
        var pitch: Double?
        var effect: VoiceEffect?
    }

    enum ReadOutcome: Equatable {
        case finished, stopped
        case error(String)
        var name: String {
            switch self { case .finished: "finished"; case .stopped: "stopped"; case .error: "error" }
        }
    }

    struct SpeakTicket: Equatable {
        let id: Int
        /// Nil when the read started now; otherwise its place in line (1 = next).
        let queuePosition: Int?
    }

    private struct QueuedSpeak {
        let id: Int
        let raw: String
        let cleaned: String
        let options: SpeakOptions
    }

    private var speakQueue: [QueuedSpeak] = []
    private var nextSpeakID = 1
    /// The ticket whose read owns the current generation, if an agent started it.
    private var activeSpeakID: Int?
    /// The words of the read `activeSpeakID` owns, when its caller follows them. It goes
    /// with the read.
    private var tracker: ReadTracker?
    private var speakOutcomes: [Int: ReadOutcome] = [:]
    static let maxSpeakQueue = 20
    private var playingText = "" // text currently being read (for the smart toggle)
    private var lastReadCleaned = ""        // last text actually read aloud (stale-read guard)
    private var lastWarningTime: Double = 0 // uptime of the last stale warning; 4s override window
    private var resetToIdleTask: Task<Void, Never>? // single in-flight error->idle timer
    private var cancellables = Set<AnyCancellable>()

    private init() {
        // Port pre-rename state before backend.modelsDir (below) creates a fresh
        // Yap directory. runOnce() is idempotent, so calling it here too — rather
        // than relying on Prefs being initialized first by declaration order — keeps
        // correctness independent of stored-property ordering.
        AppMigration.runOnce()
        downloader = ModelDownloader(modelsDir: backend.modelsDir)
        hotkey.onFire = { [weak self] in self?.triggerRead() }
        TextCapture.trackFrontApp()
        // When and how long, never what was being read.
        audio.onGap = { Log.write(String(format: "speech gap: %.2f s", $0)) }
        // Live transport: dragging speed/pitch/volume affects audio immediately,
        // including whatever is currently streaming.
        prefs.$speed.sink { [weak self] in self?.audio.setRate(Float($0)) }.store(in: &cancellables)
        prefs.$pitch.sink { [weak self] in self?.audio.setPitch(cents: Float($0)) }.store(in: &cancellables)
        prefs.$volume.sink { [weak self] in self?.audio.setVolume(Float($0)) }.store(in: &cancellables)
        // Pre-warm the HD model when the user switches to it / changes voice, so
        // the first read isn't a cold ~8s wait. Switching *away* to Kokoro offloads
        // Pocket (the memory hog) so only the active engine stays resident.
        prefs.$engine.dropFirst().sink { [weak self] engine in
            if engine == "pocket" { self?.warmHD() }   // warmHD offloads Kokoro after warming
            else { self?.offloadInactiveEngine(activeEngine: engine) }  // now on Kokoro: drop Pocket
        }.store(in: &cancellables)
        prefs.$hdVoice.dropFirst().sink { [weak self] _ in
            if self?.prefs.engine == "pocket" { self?.warmHD() }
        }.store(in: &cancellables)
        // The menu shows the download, but observing the downloader itself would
        // re-render it on every progress tick. Mirror only the on/off.
        downloader.$downloading.removeDuplicates().sink { [weak self] in
            self?.kokoroDownloading = $0
        }.store(in: &cancellables)
        // Load the new files wherever the download was started (launch, a read,
        // or Settings), even with the Settings window closed.
        downloader.$done.removeDuplicates().filter { $0 }.sink { [weak self] _ in
            self?.reloadAfterKokoroDownload()
        }.store(in: &cancellables)
        // Turning reading on later is the same first run as a launch with it on.
        prefs.$voiceEnabled.dropFirst().removeDuplicates().filter { $0 }.sink { [weak self] _ in
            self?.downloadVoiceIfMissing("reading turned on")
        }.store(in: &cancellables)
    }

    /// No voice can speak until one is on disk, so with neither Kokoro nor Pocket
    /// installed, fetch Kokoro (~340 MB, pinned SHA-256) without waiting for a
    /// click. Pocket installed means the user can already speak, and may have
    /// deleted Kokoro on purpose, so it is left alone. Returns whether a download
    /// is running.
    @discardableResult
    func downloadVoiceIfMissing(_ why: String) -> Bool {
        guard !backend.kokoroFilesOnDisk, !backend.hdInstalledOnDisk, !deletingKokoro else {
            return downloader.downloading
        }
        if !downloader.downloading {
            Log.write("no voice installed: downloading Kokoro (\(why))")
            downloader.start()
        }
        return true
    }

    /// Keep only the active engine resident, freeing the other's memory (Pocket +
    /// torch is ~700MB). Safe: both synth paths lazily reload on the next read, and
    /// switching engines re-warms the target. Exception: if the user opted to keep
    /// Pocket pre-loaded ("Pre-load Pocket at launch"), don't offload it while on
    /// Kokoro — that toggle explicitly trades memory for zero cold start.
    func offloadInactiveEngine(activeEngine: String? = nil) {
        // The $engine sink fires inside `willSet`, where `prefs.engine` still holds
        // the OLD value — so that caller passes the new engine explicitly. Other
        // callers (deferred Tasks, post-warm) run after the store and can read it.
        let active = activeEngine ?? prefs.engine
        let inactive = active == "pocket" ? "kokoro" : "pocket"
        if inactive == "pocket" && prefs.autoLoadHD { return }
        // Don't offload mid-read — a streaming read belongs to whatever engine was
        // active when it started, which may be `inactive` after a switch. Evaluate
        // this SYNCHRONOUSLY: a read that begins after this point runs on the (now)
        // active engine, so unloading the inactive one stays safe. Deferring the
        // check into the Task would see `.reading` in the common switch-then-read
        // flow and wrongly skip the offload, defeating the memory reclaim.
        guard status != .reading, status != .paused else { return }
        Task {
            // Re-check the target is still inactive: a rapid switch-back could have
            // re-activated it between scheduling and now.
            guard prefs.engine != inactive else { return }
            await backend.client.unloadEngine(inactive)
        }
    }

    private var warming = false
    func warmHD() {
        // Don't warm during playback — the backend serializes model access, but
        // warming mid-read would just stall the read behind a throwaway generate.
        guard hdInstalled, !warming, status != .reading, status != .paused else { return }
        warming = true
        let voice = prefs.hdVoice
        Task {
            let loaded = await backend.client.warmPocket(voice: voice)
            warming = false
            hdWarm = loaded
            // Only chase the follow-ups on a SUCCESSFUL load. If the warm failed
            // (loaded=false), calling refreshHD() would set hdWarm=false and its
            // own auto-warm would re-fire warmHD() → a tight failing loop that
            // spams the backend. On failure we stop; the next user action retries.
            guard loaded else { return }
            // Warming loaded the model, which may have loaded the cloning weights.
            // refreshHD re-reads engine status (flips cloningReady) AND re-runs the
            // demote guard — so a successful load without cloning support demotes
            // the clone now instead of 403-ing on the next read.
            refreshHD()
            // Only the active engine need stay resident; reclaim the other's RAM.
            offloadInactiveEngine()
        }
    }

    /// On first run, copy the bundled open starter voices into the writable
    /// hd-voices dir so HD has voices out of the box. Never overwrites existing.
    private func seedStarterVoices() {
        let fm = FileManager.default
        let existing = (try? fm.contentsOfDirectory(at: hdVoicesDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }) ?? []
        guard existing.isEmpty,
              let bundled = Bundle.main.resourceURL?.appending(path: "hd-voices"),
              let clips = try? fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil) else { return }
        for clip in clips where clip.pathExtension == "wav" {
            try? fm.copyItem(at: clip, to: hdVoicesDir.appending(path: clip.lastPathComponent))
        }
    }

    /// Rename any cloned clip whose filename stem isn't a legal voice id.
    ///
    /// Before the importer slugified, a free-form name reached disk verbatim, so
    /// "My Sam.wav" was listed, selectable and permanently mute — the backend
    /// resolves the id through a `[A-Za-z0-9_-]` guard. Renaming in place makes
    /// those clips speak again and carries the current selection across. Skips
    /// rather than clobbers when a legal file of that name already exists, and
    /// skips a stem with nothing sluggable left (emoji only) — there is no name
    /// to rename it to that the user would recognize.
    private func repairHDVoiceIDs() {
        let after = AppState.selection(after: AppState.repairVoiceIDs(in: hdVoicesDir),
                                       current: prefs.hdVoice)
        if after != prefs.hdVoice { prefs.hdVoice = after }
    }

    /// Where the selected voice lands after a repair pass: follow a rename, drop
    /// an id nothing on this machine can resolve (empty — `refreshHD()` then picks
    /// a working default), keep anything else.
    ///
    /// Dropping is safe to decide from the id alone: a clip the repair could not
    /// rename is still listed and still selectable, and its id is one the backend
    /// *structurally* refuses, so every read, preview and export off it is a 400.
    /// That is a string check, not a question about whether cloning has loaded, so
    /// unlike a `cloning`-based demote it cannot misfire during the lazy warm-up.
    nonisolated static func selection(after r: VoiceIDRepair, current: String) -> String {
        if let hit = r.renamed.first(where: { $0.0 == current }) { return hit.1 }
        if !current.isEmpty, r.unresolved.contains(current) { return "" }
        return current
    }

    /// What a repair pass did: clips renamed onto a legal id, and clips left
    /// behind because there was nowhere safe to put them.
    struct VoiceIDRepair {
        /// (old id, new id) so a caller can carry the current selection across.
        var renamed: [(String, String)] = []
        /// Ids still on disk that the backend will refuse — a rename that would
        /// have clobbered a working voice, or a stem with nothing sluggable left.
        var unresolved: [String] = []
    }

    /// The file half of the repair: rename each illegally-named clip in `dir`.
    /// Static + FileManager-only, so `--selftest` can exercise the no-data-loss
    /// path on a temp dir (same shape as `AppMigration.merge`).
    nonisolated static func repairVoiceIDs(in dir: URL, fm: FileManager = .default) -> VoiceIDRepair {
        guard let clips = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return VoiceIDRepair() }
        var out = VoiceIDRepair()
        for clip in clips.sorted(by: { $0.path < $1.path }) where clip.pathExtension == "wav" {
            let stem = clip.deletingPathExtension().lastPathComponent
            guard !VoiceID.isLegal(stem) else { continue }
            // Never overwrite: a colliding target is a voice that already works,
            // and an unsluggable stem has no name a user would recognize. Keep the
            // file (it is the user's only copy of that recording) and report the id
            // so the caller can stop it being the active selection.
            guard let id = VoiceID.slug(stem) else { out.unresolved.append(stem); continue }
            let dest = dir.appending(path: "\(id).wav")
            guard !fm.fileExists(atPath: dest.path) else { out.unresolved.append(stem); continue }
            guard (try? fm.moveItem(at: clip, to: dest)) != nil else {
                out.unresolved.append(stem); continue
            }
            out.renamed.append((stem, id))
        }
        return out
    }

    func bootstrap() {
        seedStarterVoices()
        repairHDVoiceIDs()
        reapplyHotKey()   // honors voiceEnabled — won't bind the hot key when reading is off
        Log.write("bootstrap: axTrusted=\(Permissions.axTrusted) readSource=\(prefs.readSource.rawValue) captureMode=\(prefs.captureMode.rawValue) voiceEnabled=\(prefs.voiceEnabled)")
        // Selection capture needs Accessibility. Prompt up front so the user
        // isn't met with a silent "No text captured" later.
        if prefs.readSource != .clipboard && !Permissions.axTrusted {
            Permissions.requestAX()
        }
        // Keep the published trust flag fresh (granting happens out of process).
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            // Timer fires on the main run loop; assert that isolation instead of
            // spinning up a fresh Task every 2s. Only WRITE on an actual change:
            // assigning to a @Published fires objectWillChange even when the value
            // is identical, which re-renders the whole menu (an expensive
            // MenuBarExtra layout pass) every 2s for nothing.
            MainActor.assumeIsolated {
                guard let self else { return }
                let trusted = Permissions.axTrusted
                if trusted != self.axTrusted { self.axTrusted = trusted }
            }
        }
        Task { await startVoice() }
        restoreCachedUpdate()
        maybeAutoCheckForUpdates()
    }

    /// The voice half of launch: bring the backend up, read what it has, and on a
    /// first run fetch a voice. Its own function so `--firstrun` drives this exact
    /// path without the hotkey, permission prompts and timers of `bootstrap`.
    func startVoice() async {
        status = .loadingModel
        await backend.start()
        let health = await backend.client.health()
        // Kokoro presence is its own files — NOT backend.ready, which is true
        // whenever any engine (incl. HD) can serve.
        modelsPresent = health?.files_present ?? backend.kokoroFilesPresent
        voices = await backend.client.voices()
        refreshHD()
        status = backend.ready ? .idle : .error(backend.lastError ?? "Backend not ready")
        if prefs.voiceEnabled { downloadVoiceIfMissing("launch") }
    }

    // MARK: - update awareness

    /// Re-show a previously-found update so the banner survives a restart within
    /// the throttle window. Drops it if the running build has since caught up.
    private func restoreCachedUpdate() {
        guard let c = prefs.cachedUpdate else { return }
        if UpdateChecker.isNewer(c.version, than: UpdateChecker.currentVersion) {
            availableUpdate = UpdateChecker.Release(version: c.version, url: c.url)
        } else {
            prefs.cachedUpdate = nil   // already updated past it — stale
        }
    }

    /// Fire the once/day auto-check if the user hasn't opted out and a day has
    /// passed. Silent — a found update surfaces as a menu banner, nothing else.
    func maybeAutoCheckForUpdates() {
        guard prefs.autoUpdateCheck else { return }
        if let last = prefs.lastUpdateCheck,
           Date().timeIntervalSince(last) < 60 * 60 * 24 { return }   // throttle: once/day
        Task { await runUpdateCheck(forceFresh: false) }
    }

    /// User-initiated "Check now" — bypasses the once/day throttle and URL cache.
    func checkForUpdatesNow() { Task { await runUpdateCheck(forceFresh: true) } }

    private func runUpdateCheck(forceFresh: Bool) async {
        if checkingForUpdate { return }
        checkingForUpdate = true
        defer { checkingForUpdate = false }
        // URLSession does the network off-main; AppState is @MainActor, so after
        // the await we're back on main to publish the result safely.
        switch await UpdateChecker.check(forceFresh: forceFresh) {
        case .update(let release):
            availableUpdate = release
            prefs.cachedUpdate = (release.version, release.url)   // survive restart
            checkedForUpdate = true
            checkFailed = false
            prefs.lastUpdateCheck = Date()          // success: arm the once/day throttle
        case .upToDate:
            availableUpdate = nil
            prefs.cachedUpdate = nil                 // nothing pending anymore
            checkedForUpdate = true
            checkFailed = false
            prefs.lastUpdateCheck = Date()          // success: arm the once/day throttle
        case .failed:
            // Do NOT stamp lastUpdateCheck (a failed check must not poison the
            // throttle — the auto-check should retry next launch) and do NOT claim
            // "up to date" — the check never completed. A previously-cached update
            // (if any) stays shown.
            checkFailed = true
        }
    }

    /// Bind the read hot key only when the reading feature is enabled; otherwise
    /// fully unbind it so it can't fire by accident.
    func reapplyHotKey() {
        if prefs.voiceEnabled { hotkey.register(prefs.hotKey) }
        else { hotkey.unregister() }
    }

    // MARK: - read pipeline

    /// `forced` is the menu's play button: a press made on purpose, with Yap in
    /// front. It reads the selection if there is one, else the clipboard, in any
    /// read source, and reads the same text again as often as it is pressed. The
    /// hotkey keeps both guards: it can fire at a window that never got focus.
    func triggerRead(forced: Bool = false) { Task { await runRead(forced: forced) } }

    /// Whether a press tries the live selection first. The Clipboard source
    /// skips it, except on a menu press with Accessibility granted: the
    /// selection gets priority there too.
    nonisolated static func capturesSelection(_ source: ReadSource, forced: Bool, axTrusted: Bool) -> Bool {
        source != .clipboard || (forced && axTrusted)
    }

    /// Whether an empty capture falls back to reading the clipboard.
    nonisolated static func fallsBackToClipboard(_ source: ReadSource, forced: Bool) -> Bool {
        source == .auto || forced
    }

    /// Whether a capture identical to the last read is refused with a warning
    /// instead of read. A second press within 4s overrides it.
    nonisolated static func refusesRepeat(forced: Bool, wasPlaying: Bool, sameAsLast: Bool,
                                          secondsSinceWarning: Double?) -> Bool {
        guard !forced, !wasPlaying, sameAsLast else { return false }
        return secondsSinceWarning.map { $0 >= 4 } ?? true
    }

    /// Apps macOS was already told to ask about this run. Once each: a user who said
    /// no must not meet the question again on every press.
    private var askedApps = Set<String>()
    private func askOnce(_ bundleID: String) {
        guard askedApps.insert(bundleID).inserted else { return }
        Permissions.request(in: bundleID)
    }

    private func runRead(forced: Bool = false) async {
        // Ignore a re-trigger fired during the (now async) capture window — the
        // first capture is still in flight; a second would just race it. Checks
        // TextCapture.isCapturing too: a trigger while already reading keeps
        // status == .reading, so the status check alone would miss it.
        if status == .capturing || TextCapture.isCapturing { return }
        if deletingKokoro || deletingHD { return }  // backend is bouncing for a delete
        let wasPlaying = (status == .reading || status == .paused)
        // Honor the "ignore re-trigger" preference if the user turned it off.
        if wasPlaying && !prefs.stopOnNewTrigger { return }

        // No voice installed at all (fresh install, nothing downloaded): say so now.
        // Otherwise the read captures text, fails inside the backend, and the only
        // sign is a menu-bar pill nobody is looking at while they press ⌘⇧R.
        // Checked on disk, not via modelsPresent/hdInstalled: those start false and
        // stay false until the backend answers, which would reject launch-time reads.
        if !wasPlaying, !backend.kokoroFilesOnDisk, !backend.hdInstalledOnDisk {
            Log.write("read aborted: no voice model installed (Settings ▸ Models)")
            // A launch download that failed (offline, say) gets another try here.
            refusePress(downloadVoiceIfMissing("read pressed")
                ? "Voice still downloading. Try again when it finishes"
                : "Voice not downloaded. Open the Yap menu ▸ Set up", idleAfter: 5)
            return
        }

        bumpGeneration()
        let gen = generation
        if !wasPlaying { status = .capturing }

        let capture: Capture
        let source = prefs.readSource
        // Allowed in some apps but not in this one (macOS 27.3): have macOS ask about
        // it. The capture then comes back empty instead of pressing ⌘C at a wall.
        let refusedApp = source == .clipboard ? nil : TextCapture.refusedApp()
        if let id = refusedApp?.bundleIdentifier { askOnce(id) }
        if !Self.capturesSelection(source, forced: forced, axTrusted: Permissions.axTrusted) {
            let pb = NSPasteboard.general.string(forType: .string) ?? ""
            TextCapture.noteClipboardRead()
            capture = Capture(text: pb, method: .clipboard)
        } else if !Self.fallsBackToClipboard(source, forced: forced) {
            capture = await TextCapture.capture(mode: prefs.captureMode)
        } else {
            // Grab the live selection (AX / synthetic ⌘C). If the app won't hand
            // it over — iTerm exposes no AX selection and drops/blocks a synthetic
            // ⌘C — fall back to whatever's on the clipboard. That's exactly right
            // for copy-on-select terminals, where selecting already put the text
            // there; the tradeoff is that with nothing selected it may read a
            // stale clipboard (use "Selected text" for strict selection-only).
            let grabbed = await TextCapture.capture(mode: prefs.captureMode, allowCopySkip: true) { old in
                // Only for a press that would be refused as a repeat: while
                // playing, the same text means stop, and that must not wait.
                !forced && !wasPlaying && self.cleanedText(old) == self.lastReadCleaned
            }
            if !grabbed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                capture = grabbed
            } else {
                let pb = NSPasteboard.general.string(forType: .string) ?? ""
                Log.write("\(forced ? "menu" : "auto"): no live selection, reading the clipboard (\(pb.count) chars)")
                capture = Capture(text: pb, method: .clipboard)
            }
        }
        // A newer trigger may have superseded us during the await — bail so we
        // don't desync state (the stale run would set .reading but its stream is
        // discarded by the generation check, leaving the app stuck).
        guard gen == generation else { return }
        lastCaptured = capture.text
        lastMethod = capture.method

        let cleaned = cleanedText(capture.text)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        // Smart toggle: pressing the shortcut while audio is playing either
        // switches to freshly-selected text, or — if nothing new is selected —
        // just stops. No need to reach for the Stop button.
        if wasPlaying {
            if trimmed.isEmpty || cleaned == playingText {
                Log.write("trigger while playing, no new text -> stop")
                stop()
                // Shown even for a stop the user meant: it is how a highlight
                // that never reached Yap tells apart from "stop".
                Notice.show("Stopped", seconds: 2)
                return
            }
            Log.write("trigger while playing, new text -> switch")
            audio.stop()   // generation already advanced; old stream is now stale
        }

        // Stale-selection guard: a synthetic ⌘C / AX read always targets the
        // *focused* window. Highlight text in a window without clicking into it
        // and focus stays put, so we recapture the previous window's selection —
        // an identical capture while idle is very likely that wrong window. Warn
        // instead of replaying; a second trigger within 4s overrides (a genuine
        // re-read of the same text just press again). Timestamp, not an async
        // flag: synchronous and immune to overlapping triggers.
        // lastWarningTime == 0 means "never warned" — check it explicitly rather
        // than rely on now - 0 >= 4, which would be false in the first 4s of
        // uptime (just-booted edge). A menu press is never guarded: Yap is in
        // front, and reading the same thing again is what the press asks for.
        let now = ProcessInfo.processInfo.systemUptime
        if !trimmed.isEmpty,
           Self.refusesRepeat(forced: forced, wasPlaying: wasPlaying, sameAsLast: cleaned == lastReadCleaned,
                              secondsSinceWarning: lastWarningTime == 0 ? nil : now - lastWarningTime) {
            lastWarningTime = now
            Log.write("read guard: capture identical to last read -> warn (possible wrong window)")
            refusePress("Same text as last read", idleAfter: 4)
            startNextQueued()   // the line waited on this capture; don't strand it
            if source == .auto { await readLateCopy(gen: gen) }
            return
        }
        lastWarningTime = 0

        lastCleaned = cleaned
        guard !trimmed.isEmpty else {
            // Distinguish "nothing selected" from "can't capture because no permission".
            if prefs.readSource != .clipboard && !Permissions.axTrusted {
                Log.write("read aborted: no capture and Accessibility not granted")
                refusePress("Allow Yap to read your selection", idleAfter: 3)
                Permissions.requestAX()
            } else if let refusedApp {
                Log.write("read aborted: not allowed in \(refusedApp.bundleIdentifier ?? "this app")")
                refusePress("Yap isn't allowed in \(refusedApp.localizedName ?? "this app")", idleAfter: 3)
            } else {
                Log.write("read aborted: no text captured (source=\(prefs.readSource.rawValue))")
                refusePress("No text captured", idleAfter: 3)
            }
            startNextQueued()   // the line waited on this capture; don't strand it
            return
        }

        await stream(cleaned, gen: gen)
    }

    /// A press refused as a repeat was mostly meant for a highlight whose copy had
    /// not arrived yet. When it does, read it, so the press need not be made again.
    /// Any newer press or read ends the wait.
    private func readLateCopy(gen: Int) async {
        guard let seen = TextCapture.lastSeenChangeCount else { return }
        let late = await TextCapture.lateCopy(on: .general, after: seen, live: { gen == self.generation }) {
            self.cleanedText($0) == self.lastReadCleaned
        }
        guard let late, gen == generation else { return }
        let cleaned = cleanedText(late)
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Log.write("read guard: the new copy arrived after the warning, reading it (\(late.count) chars)")
        TextCapture.noteClipboardRead()
        lastWarningTime = 0
        lastCaptured = late
        lastCleaned = cleaned
        lastMethod = .clipboard
        await stream(cleaned, gen: gen)
    }

    /// Read a specific string directly (e.g. from the macOS Services menu),
    /// bypassing capture. Supersedes any current read.
    func readAloud(_ raw: String) {
        if deletingKokoro || deletingHD { return }  // backend is bouncing for a delete
        let cleaned = cleanedText(raw)
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        bumpGeneration()
        let gen = generation
        audio.stop()
        lastCaptured = raw
        lastCleaned = cleaned
        lastMethod = .none
        // Reflect "starting" now — stream() runs on the next loop cycle, and we
        // just stopped audio, so without this the UI would briefly show the old
        // (e.g. .reading) state with nothing playing.
        status = .loadingModel
        preparing = true
        Task { await stream(cleaned, gen: gen) }
    }

    // MARK: agent speak

    /// Check an agent's voice/engine/speed against what this Mac can actually
    /// speak, and fill the gaps from the user's selection.
    ///
    /// Only an OVERRIDDEN voice or engine is validated: the user's own selection
    /// is trusted exactly as the hotkey trusts it, so a request that overrides
    /// nothing never fails on a voice list that has not loaded yet. Pure and
    /// static so `--selftest` can exercise it.
    nonisolated static func resolveRead(_ o: SpeakOptions, combined: [EngineVoice], hdInstalled: Bool,
                                        prefsEngine: String, prefsVoice: String, prefsHDVoice: String,
                                        prefsSpeed: Double) -> Result<ReadParams, APIError> {
        var engine = o.engine
        var voice = o.voice
        // "kokoro:am_puck" is the id /voices prints; accept it whole.
        if let v = voice, let colon = v.firstIndex(of: ":") {
            let e = String(v[..<colon])
            guard e == "kokoro" || e == "pocket" else {
                return .failure(APIError(400, "bad_voice", "Voice '\(v)' has an unknown engine prefix '\(e)'. Use kokoro or pocket."))
            }
            if let given = engine, given != e {
                return .failure(APIError(400, "bad_voice", "Voice '\(v)' belongs to engine \(e), not \(given)."))
            }
            engine = e
            voice = String(v[v.index(after: colon)...])
        }
        let eff = engine ?? prefsEngine
        let speed = o.speed ?? prefsSpeed
        let overridden = engine != nil || voice != nil
        let id = voice ?? (eff == "pocket" ? prefsHDVoice : prefsVoice)
        let read = ReadParams(engine: eff, voice: id, speed: speed, pitch: o.pitch, effect: o.effect)
        guard overridden else { return .success(read) }
        if eff == "pocket" && !hdInstalled {
            return .failure(APIError(400, "engine_unavailable", "The Pocket engine is not installed. Install it from Yap Settings, Engine."))
        }
        if id.isEmpty {
            return .failure(APIError(400, "bad_voice", "No \(eff) voice is selected. Pass \"voice\"; GET /voices lists them."))
        }
        guard !combined.isEmpty else {
            return .failure(APIError(503, "voices_not_loaded", "Yap has not loaded its voice list yet. Try again in a moment."))
        }
        guard let hit = combined.first(where: { $0.engine == eff && $0.voiceId == id }) else {
            return .failure(APIError(400, "bad_voice", "Unknown \(eff) voice '\(id)'. GET /voices lists them."))
        }
        guard hit.available else {
            return .failure(APIError(409, "voice_unavailable", "Voice '\(id)' needs voice cloning, which is not ready."))
        }
        return .success(read)
    }

    /// Speak `raw` for an agent, through the same player the hotkey uses, so the
    /// menu bar's pause and stop govern it. `interrupt` replaces whatever is
    /// reading and empties the line; without it the request waits its turn.
    func speak(_ raw: String, options: SpeakOptions, interrupt: Bool) -> Result<SpeakTicket, APIError> {
        if deletingKokoro || deletingHD {
            return .failure(APIError(503, "busy", "Yap is changing its voice models. Try again in a moment."))
        }
        switch Self.resolveRead(options, combined: combinedVoices, hdInstalled: hdInstalled,
                                prefsEngine: prefs.engine, prefsVoice: prefs.voice,
                                prefsHDVoice: prefs.hdVoice, prefsSpeed: prefs.speed) {
        case .failure(let e): return .failure(e)
        case .success: break
        }
        // `raw` stays as sent: the word places are offsets into it. What is spoken is LF-only.
        let cleaned = self.cleaned(raw, options)
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(APIError(400, "empty_text", "Nothing left to say after cleanup. Pass \"clean\": false to speak the text as written."))
        }
        let id = nextSpeakID
        nextSpeakID += 1
        // .capturing counts as busy: a hotkey read is still capturing its
        // selection and will read it, so a non-interrupting request must wait
        // its turn rather than bump the generation and cancel that read.
        let playing = status == .reading || status == .paused || status == .capturing || activeSpeakID != nil
        if !interrupt && playing {
            guard speakQueue.count < Self.maxSpeakQueue else {
                return .failure(APIError(429, "queue_full", "Yap already has \(Self.maxSpeakQueue) requests waiting to be spoken."))
            }
            speakQueue.append(QueuedSpeak(id: id, raw: raw, cleaned: cleaned, options: options))
            return .success(SpeakTicket(id: id, queuePosition: speakQueue.count))
        }
        beginSpeak(QueuedSpeak(id: id, raw: raw, cleaned: cleaned, options: options), keepQueue: !interrupt)
        return .success(SpeakTicket(id: id, queuePosition: nil))
    }

    private func beginSpeak(_ q: QueuedSpeak, keepQueue: Bool) {
        // Re-resolved here, not trusted from the request: a queued item may start
        // minutes later, after the user changed engines or deleted a model.
        let params: ReadParams
        switch Self.resolveRead(q.options, combined: combinedVoices, hdInstalled: hdInstalled,
                                prefsEngine: prefs.engine, prefsVoice: prefs.voice,
                                prefsHDVoice: prefs.hdVoice, prefsSpeed: prefs.speed) {
        case .success(let p): params = p
        case .failure(let e):
            recordOutcome(q.id, .error(e.message))
            startNextQueued()
            return
        }
        bumpGeneration(keepQueue: keepQueue)
        let gen = generation
        audio.stop()
        activeSpeakID = q.id
        tracker = q.options.words ? ReadTracker(sent: q.raw, cleaned: q.cleaned) : nil
        lastCaptured = q.raw
        lastCleaned = q.cleaned
        lastMethod = .none
        status = .loadingModel
        preparing = true
        Task { await stream(q.cleaned, gen: gen, params: params, speakID: q.id) }
    }

    /// The line advances when a read ends on its own. A stop empties it instead.
    private func startNextQueued() {
        guard activeSpeakID == nil, status != .reading, status != .paused, status != .capturing,
              !speakQueue.isEmpty else { return }
        beginSpeak(speakQueue.removeFirst(), keepQueue: true)
    }

    private func clearSpeakQueue() {
        for q in speakQueue { recordOutcome(q.id, .stopped) }
        speakQueue.removeAll()
    }

    private func recordOutcome(_ id: Int, _ outcome: ReadOutcome) {
        if speakOutcomes[id] == nil { speakOutcomes[id] = outcome }
        // Bounded: a long-lived app answers thousands of requests.
        if speakOutcomes.count > 64 { speakOutcomes = speakOutcomes.filter { $0.key > id - 64 } }
    }

    /// Settle the ticket that owned the read that just ended. A ticket that
    /// already has an outcome keeps it, so a stop that races a natural finish
    /// reports whichever happened first.
    private func finishSpeak(_ id: Int?, _ outcome: ReadOutcome) {
        guard let id else { return }
        recordOutcome(id, outcome)
        if activeSpeakID == id { activeSpeakID = nil; tracker = nil }
    }

    /// The word of request `id` that is heard now, as a place in the text it sent. Outer
    /// nil: nothing is heard yet, or that request is not the one being read.
    func heardWord(_ id: Int) -> WordPlace?? {
        guard activeSpeakID == id, let tracker else { return nil }
        let heard = audio.heardSeconds
        return heard > 0 ? tracker.word(at: heard) : nil
    }

    /// How one agent request ended; nil while it is still queued or speaking.
    ///
    /// A ticket that is neither playing, waiting nor recorded has been settled and
    /// pruned from the bounded record, so it reads as stopped rather than as
    /// still pending: a waiter must never poll forever on an id nothing will settle.
    func speakOutcome(_ id: Int) -> ReadOutcome? {
        if let o = speakOutcomes[id] { return o }
        let pending = id == activeSpeakID || speakQueue.contains { $0.id == id }
        return pending ? nil : .stopped
    }

    /// Items waiting behind the current read.
    var speakQueueCount: Int { speakQueue.count }

    /// An agent gave up waiting (its connection closed): stop its read if it is
    /// the one playing, or take it out of the line.
    func cancelSpeak(_ id: Int) {
        if activeSpeakID == id {
            bumpGeneration(keepQueue: true)
            audio.stop()
            playingText = ""
            preparing = false
            status = .idle
            startNextQueued()
            return
        }
        if let i = speakQueue.firstIndex(where: { $0.id == id }) {
            speakQueue.remove(at: i)
            recordOutcome(id, .stopped)
        }
    }

    /// Flow control for a streaming read, handed to `BackendClient.streamPCM`.
    ///
    /// Suspends while the player is more than `AudioPlayer.maxQueuedSeconds`
    /// ahead of the listener, and reports `false` once a newer read (or `stop()`)
    /// has bumped `generation`, which tears the stream down instead of merely
    /// discarding its bytes. The loop itself is `AudioPlayer.gate`; this only
    /// supplies the main-actor sample it polls.
    private func streamGate(gen: Int) -> @Sendable () async -> Bool {
        AudioPlayer.gate { [weak self] in
            guard let self else { return (live: false, queued: 0) }
            return await MainActor.run {
                (live: gen == self.generation, queued: self.audio.queuedSeconds)
            }
        }
    }

    /// Drain a read for as long as its generation remains current. Playback
    /// status can be changed by unrelated work while audio is still queued, so
    /// it must not decide whether this read gets its completion callback.
    static func drainRead(
        generationIsCurrent: @MainActor () -> Bool,
        audioHasQueued: @MainActor () -> Bool,
        onFinished: @MainActor () -> Void
    ) async {
        while generationIsCurrent() && audioHasQueued() {
            // do/catch (not try?) so a cancellation breaks the drain instead
            // of being swallowed and spinning against the generation check.
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { break }
        }
        if generationIsCurrent() { onFinished() }
    }

    /// Shared synth + playback path: ensure the backend is up, then stream the
    /// cleaned text for this generation. Used by both the hotkey and Services.
    ///
    /// `params` is the agent API's per-request voice/engine/speed. Nil means "what
    /// the user has selected", read here, so the hotkey and Services paths are
    /// unchanged. It is carried down this call instead of being written into
    /// `prefs`: a request must never change the user's own choice.
    private func stream(_ cleaned: String, gen: Int, params: ReadParams? = nil, speakID: Int? = nil) async {
        // readAloud() hops through a Task before calling us, so a newer trigger
        // may have bumped generation already — bail before touching shared state.
        guard gen == generation else { return }
        if backend.needsStart {
            status = .loadingModel
            await backend.start()
            guard gen == generation else { return }
            if !backend.ready {
                let why = backend.lastError ?? "Backend not ready"
                status = .error(why)
                finishSpeak(speakID, .error(why))
                startNextQueued()
                return
            }
        }

        let p = params ?? ReadParams(engine: prefs.engine, voice: activeVoice, speed: prefs.speed)
        playingText = cleaned
        lastReadCleaned = cleaned   // remember for the stale-selection guard (covers Services reads too)
        // Log what we're about to speak (both hotkey + Services reads land here,
        // past the empty/failed-capture guards) so it's recoverable from History.
        HistoryStore.shared.recordSpoken(cleaned,
            detail: "\(p.engine == "pocket" ? "Pocket" : "Kokoro") · \(p.voice)\(speakID == nil ? "" : " · agent")")
        status = .reading
        preparing = true   // first audio not here yet (Pocket cold-load takes a moment)
        preparingDetail = prepDetail(engine: p.engine)
        // Counts what actually reached the player, so a stream that dies mid-read
        // can say how far it got instead of failing silently (see the catch).
        let delivered = ByteCounter()
        let tracker = speakID == nil ? nil : self.tracker
        do {
            // Inside the do so an engine-start failure is caught below (park +
            // error) instead of scheduling into a dead engine and hanging the drain.
            try audio.start(volume: Float(prefs.volume), pitchCents: Float(p.pitch.map { $0 * 100 } ?? prefs.pitch),
                            rate: Float(p.speed), effect: p.effect,
                            cushionSeconds: 0.35)   // Pocket is ~10x realtime; Kokoro is instant
            // Speed is applied at playback (real-time, both engines), so the
            // backend synthesizes at 1.0 and pauses stretch along with it.
            try await backend.client.streamPCM(text: cleaned, voice: p.voice,
                                                speed: 1.0, pauseScale: prefs.pauseScale,
                                                engine: p.engine,
                                                pitch: p.pitch ?? prefs.pitch / 100,
                                                awaitCapacity: streamGate(gen: gen),
                                                onMark: tracker.map { t in { t.mark($0) } }) { [weak self] data in
                guard let self, gen == self.generation else { return }
                delivered.add(data.count)
                self.audio.feed(data)   // scheduling is thread-safe
                tracker?.audio(data)
                // @Published writes MUST be on the main actor (the stream
                // callback runs off-main); doing it here crashed the menu bar.
                Task { @MainActor in
                    if self.preparing { self.preparing = false }
                    if p.engine == "pocket" { self.hdWarm = true }
                }
            }
            // Superseded: the newer read already called audio.stop()/start() and
            // owns the player, so everything below belongs to it, not us. Bail
            // before flush() — it would set `ended` on the new session and, if the
            // new read hasn't primed yet, start it early on a short cushion.
            // (Pre-gate this was near-harmless because a stale stream only got
            // here after downloading the whole document, long after the new read
            // had primed. The gate returns the moment it's superseded — right
            // inside that window — so it has to be guarded now.)
            guard gen == generation else { return }
            audio.flush()   // stream ended — play any sub-cushion remainder
            // drain
            await Self.drainRead(
                generationIsCurrent: { gen == self.generation },
                audioHasQueued: { self.audio.hasQueued }
            ) {
                audio.stop()   // playback drained — park the audio engine (stop idle CPU spin)
                status = .idle; playingText = ""; preparing = false
                finishSpeak(speakID, .finished)
                startNextQueued()
            }
        } catch {
            // audio.start() already ran, so park the engine here too — otherwise a
            // mid-stream backend error leaves it running (the very idle drain we fix).
            // Only for a read that is still current: a superseded one throws when
            // its cancelled URLSession task unwinds, which is us tearing it down on
            // purpose, not a failure worth logging or showing.
            if gen == generation {
                // A stream that dies mid-read is the quiet failure mode: the voice
                // just stops, and the error badge is gone in 3s. Log how far it got —
                // that is what makes a truncated read diagnosable after the fact
                // instead of a report that "it cut off somewhere near the end".
                Log.write(String(format: "read stream failed after %.1fs of audio: %@",
                                 Double(delivered.value / 2) / 24000.0, error.localizedDescription))
                audio.stop(); preparing = false; status = .error(error.localizedDescription); resetToIdle(after: 3)
                finishSpeak(speakID, .error(error.localizedDescription))
                startNextQueued()
            }
        }
    }

    /// Language-appropriate preview line so non-English voices phonemize
    /// real text in their own language instead of mangled English.
    static func sampleText(for voice: String) -> String {
        switch voice.prefix(2) {
        case "ef", "em": return "Hola, esta es una prueba de la voz."
        case "ff":       return "Bonjour, ceci est un test de la voix."
        case "hf", "hm": return "नमस्ते, यह आवाज़ का एक परीक्षण है।"
        case "if", "im": return "Ciao, questa è una prova della voce."
        case "jf", "jm": return "こんにちは、これは音声のテストです。"
        case "pf", "pm": return "Olá, este é um teste da voz."
        case "zf", "zm": return "你好，这是语音测试。"
        default:         return "This is a preview of the selected voice."
        }
    }

    func cleanedText(_ raw: String) -> String {
        Preprocess.clean(raw, options: Preprocess.options(for: prefs.profile), custom: prefs.customRules)
    }

    /// Audible "that didn't work" cue when a read can't start — nothing captured,
    /// a stale/wrong-window selection, or no Accessibility. You're already waiting
    /// for speech, so silence reads as "still working"; this distinct error sound
    /// says "nope, try again" so you're not left hanging. Off via Settings.
    private func playFailCue() {
        guard !prefs.muteAllSounds, prefs.failChime else { return }
        NSSound(named: "Funk")?.play()
    }

    /// A read press that will not start a read: say so in the menu bar, with the
    /// fail chime, and next to the pointer (`Notice`), which still shows with
    /// sounds muted.
    private func refusePress(_ title: String, idleAfter: Double) {
        status = .error(title)
        playFailCue()
        Notice.show(title)
        resetToIdle(after: idleAfter)
    }

    /// What to show while waiting for first audio — flags the Pocket cold-load.
    private func prepDetail(engine: String? = nil) -> String {
        if (engine ?? prefs.engine) == "pocket" {
            return hdWarm ? "Generating Pocket audio…" : "Loading Pocket voice — first use, a few sec…"
        }
        return "Preparing voice…"
    }

    // MARK: - transport

    func pause() { if status == .reading { audio.pause(); status = .paused } }
    func resume() { if status == .paused, audio.resume() { status = .reading } }
    func togglePlayPause() { status == .paused ? resume() : pause() }

    func stop() {
        bumpGeneration()
        audio.stop()
        playingText = ""
        preparing = false
        status = .idle
    }

    /// Speak a short sample in the selected voice. `text` replaces the stock
    /// sample (the Clone sheet's "hear your new voice").
    func testVoice(_ text: String? = nil) {
        if deletingKokoro || deletingHD { return }  // backend is bouncing for a delete
        Task {
            if !backend.ready { await backend.start() }
            guard backend.ready else { status = .error("Backend not ready"); return }
            bumpGeneration()
            let gen = generation
            status = .reading
            preparing = true
            preparingDetail = prepDetail()
            do {
                try audio.start(volume: Float(prefs.volume), pitchCents: Float(prefs.pitch), rate: Float(prefs.speed),
                                cushionSeconds: 0.35)
            } catch {
                status = .error("Audio output unavailable"); preparing = false; resetToIdle(after: 3); return
            }
            let sample = text ?? (prefs.engine == "pocket"
                ? "This is a preview of the selected Pocket voice."
                : Self.sampleText(for: prefs.voice))
            // Same error handling as stream(): `try?` here would swallow a 500 or
            // a stream that stopped partway and then flush, drain and report
            // .idle — the preview would just be short, and the user would blame
            // the voice. A superseded preview still throws when its cancelled
            // URLSession task unwinds, so the catch guards on generation too.
            do {
                try await backend.client.streamPCM(text: sample, voice: activeVoice, speed: 1.0,
                                                   pauseScale: prefs.pauseScale, engine: prefs.engine,
                                                   pitch: prefs.pitch / 100,
                                                   awaitCapacity: streamGate(gen: gen)) { [weak self] d in
                    guard let self, gen == self.generation else { return }
                    self.audio.feed(d)
                    Task { @MainActor in if self.preparing { self.preparing = false } }
                }
            } catch {
                if gen == generation {
                    Log.write("voice preview failed: \(error.localizedDescription)")
                    audio.stop(); preparing = false
                    status = .error(error.localizedDescription); resetToIdle(after: 3)
                }
                return
            }
            guard gen == generation else { return }   // superseded — see stream()
            audio.flush()
            while gen == generation && audio.hasQueued {
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { break }
            }
            if gen == generation { audio.stop(); preparing = false; status = .idle }
        }
    }

    // MARK: - Pocket engine (HD / cloning)

    var hdVoicesDir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Yap/hd-voices")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// On-demand Pocket engine + weights (torch, pocket-tts, model files) — not
    /// bundled; installed here via Settings ▸ Voices. Used by the Models tab to
    /// report Pocket status alongside Kokoro. Sibling of hd-voices, so derive it
    /// from hdVoicesDir to reuse that base (no duplicate Application Support lookup).
    var hdPackagesDir: URL {
        hdVoicesDir.deletingLastPathComponent().appending(path: "hd-packages")
    }

    /// Whether cloning weights from Yap's pinned CC-BY-4.0 mirror are loaded.
    @Published var cloningReady = false      // weights LOADED (engine is lazy)
    @Published var cloningInstalled = false  // weights ON DISK
    @Published var installingCloning = false // fetch in flight

    func refreshHD() {
        Task { await refreshHDAsync(using: backend.client) }
    }

    /// Fetch Pocket state and apply it before returning. Callers that need the
    /// installed status immediately after an operation must await this instead of
    /// starting a fire-and-forget task.
    func refreshHDAsync(using client: BackendClient) async {
        let e = await client.engines()
        hdInstalled = e.pocket?.installed ?? false
        hdWarm = e.pocket?.loaded ?? false
        cloningReady = e.pocket?.cloning ?? false
        cloningInstalled = e.pocket?.cloning_installed ?? false
        hdVoices = await client.voices(engine: "pocket")
        // Demote a cloned selection to a safe catalog voice ONLY when cloning
        // is *genuinely* unavailable — i.e. the model has loaded and cloning
        // still came back off (the weights are not on disk). Key on the *loaded*
        // cloning verdict, never on whether the weights merely exist: the two
        // disagree during the lazy warm-up, and demoting on the wrong one is
        // what silently reset the user's clone on every launch. If the model
        // just isn't warm yet, cloning is merely *pending* (the engine is lazy,
        // so `cloning` reads false before warmHD() loads it) — leave it; warmHD()
        // below loads the model and a follow-up refreshHD() flips it true.
        // Demoting on pending is what silently dropped the clone on every restart.
        let modelLoaded = e.pocket?.loaded ?? false
        let cloningUnavailable = modelLoaded && !cloningReady
        let selectedIsCloned = hdVoices.first(where: { $0.id == prefs.hdVoice })?.needs_cloning == true
        if prefs.hdVoice.isEmpty || (selectedIsCloned && cloningUnavailable),
           let v = defaultPocketVoiceId {
            prefs.hdVoice = v
        }
        // Auto pre-load the Pocket model so the first read isn't a cold wait.
        // Fires once per backend session (until loaded) when installed and
        // either it's the active engine or auto-load is on.
        if hdInstalled && !hdWarm && (prefs.autoLoadHD || prefs.engine == "pocket") {
            warmHD()
        }
    }

    /// Install HD deps (streams progress), then restart the backend into the
    /// combined env so both engines are live.
    /// Is `url` a directory we are allowed to delete, i.e. one of ours?
    ///
    /// Both delete targets are built by walking up from another path, so a bug in
    /// that arithmetic would aim the delete somewhere real. This refuses anything
    /// that is not a directory sitting directly inside Application Support/Yap, so
    /// a miscomputed path fails instead of removing a user's folder. Pure + static
    /// so `--selftest` can exercise it.
    nonisolated static func isDeletableAppSupportDir(_ url: URL) -> Bool {
        let support = URL(fileURLWithPath: NSHomeDirectory())
            .appending(path: "Library/Application Support/Yap").standardizedFileURL
        let target = url.standardizedFileURL
        // Compare PATHS, not URLs: deletingLastPathComponent() leaves a trailing
        // slash, so URL equality is false for the very directory we mean and the
        // guard would refuse everything, making delete a silent no-op.
        guard target.deletingLastPathComponent().path == support.path else { return false }
        guard !target.lastPathComponent.isEmpty, target.lastPathComponent != "." else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir),
              isDir.boolValue else { return false }
        return true
    }

    /// Total on-disk size of a directory, in bytes (0 if missing). static + pure
    /// FileManager so callers run it off the main actor without capturing any
    /// @MainActor state (it walks the whole tree — never call it from a body).
    nonisolated static func dirSizeBytes(_ url: URL) -> Int64 {
        guard let en = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isDirectoryKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in en {
            let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isDirectoryKey])
            if v?.isDirectory == true { continue }  // count files only
            total += Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
        }
        return total
    }

    /// Delete the Kokoro model files to reclaim disk. The app can't speak with
    /// Kokoro until it's re-downloaded; callers should confirm first. Bounces the
    /// backend so its in-memory state matches disk.
    func deleteKokoroModel() {
        guard backend.ownsProcess else { return }  // unsafe against a reused backend
        guard !deletingKokoro, !deletingHD else { return }  // one delete at a time
        stop()                  // stop playback
        deletingKokoro = true   // block download/re-trigger until the bounce finishes
        modelsPresent = false   // reflect immediately
        let dir = backend.modelsDir
        Task {
            // Terminate the backend PROCESS and wait for it to exit so it isn't
            // holding the model files open, then delete and relaunch against the
            // now-empty dir. (stop() above only stops playback.)
            await backend.stopAndWait()
            await Task.detached(priority: .background) {
                do { try FileManager.default.removeItem(at: dir) }
                catch { Log.write("delete Kokoro model failed: \(error)") }
            }.value
            await backend.start()
            modelsPresent = backend.kokoroFilesPresent
            status = backend.ready ? .idle : .error(backend.lastError ?? "Backend not ready")
            deletingKokoro = false
        }
    }

    /// After (re)downloading the Kokoro model, the already-running sidecar won't
    /// pick up the new files on its own — restart it so it loads them, then sync
    /// UI state. (Codex P1: start() would just reuse the running, model-less
    /// process.)
    func reloadAfterKokoroDownload() {
        Task {
            await backend.restart()
            modelsPresent = backend.kokoroFilesPresent
            // The list came back empty while the model was missing; nothing else
            // asks again, so the picker stayed empty until the next launch.
            voices = await backend.client.voices()
            status = backend.ready ? .idle : .error(backend.lastError ?? "Backend not ready")
        }
    }

    /// Delete the on-demand Pocket engine + weights (~1 GB) to reclaim disk. Falls
    /// back to Kokoro if Pocket was the active engine. Re-installable from this tab
    /// or Settings ▸ Voices. Callers should confirm first.
    func deleteHDModel() {
        guard backend.ownsProcess else { return }  // unsafe against a reused backend
        guard !deletingKokoro, !deletingHD else { return }  // one delete at a time
        stop()                  // stop playback
        deletingHD = true       // block install/re-trigger until the bounce finishes
        hdInstalled = false     // reflect immediately
        if prefs.engine == "pocket" { prefs.engine = "kokoro" }
        let dir = hdPackagesDir
        // The cloning weights are Pocket's too, so "delete Pocket to reclaim disk"
        // has to take them: leaving 209 MB behind is exactly the disk the user was
        // trying to get back. Cloned VOICES (hd-voices) still stay -- those are the
        // user's own recordings, not something we can re-download.
        let weights = hdVoicesDir.deletingLastPathComponent().appending(path: "pocket-weights")
        Task {
            // Terminate the backend PROCESS and wait for it to exit so it isn't
            // importing torch from hd-packages while we delete it, then relaunch in
            // the Kokoro-only env.
            await backend.stopAndWait()
            await Task.detached(priority: .background) {
                // A REAL delete, not the Trash. The user pressed Delete in Settings
                // to get ~1.2 GB back, and trashing it frees nothing until they
                // empty the Trash, so the button would not do the one thing it is
                // for. Safe because every byte here is re-downloadable: the engine
                // reinstalls from pip and the cloning weights from their mirror.
                // (Lino, 2026-08-30. This is a product decision about a button the
                // user clicked, distinct from how an AGENT deletes files.)
                //
                // The paths are COMPUTED, though, so they are still guarded first:
                // recoverability was the half that got dropped, not validation.
                for target in [dir, weights] where AppState.isDeletableAppSupportDir(target) {
                    do { try FileManager.default.removeItem(at: target) }
                    catch CocoaError.fileNoSuchFile { continue }   // never installed
                    catch { Log.write("delete \(target.lastPathComponent) failed: \(error)") }
                }
            }.value
            await backend.start()
            refreshHD()
            status = backend.ready ? .idle : .error(backend.lastError ?? "Backend not ready")
            deletingHD = false
        }
    }

    /// Install the HD engine, streaming progress via `onLine`. Awaitable so
    /// callers can flip their own UI flags on completion instead of scraping the
    /// log text.
    func installHD(onLine: @escaping (String) -> Void) async {
        guard !installingHD else { return }   // one install at a time
        installingHD = true
        defer { installingHD = false }
        do {
            try await backend.client.installPocket { line in
                Task { @MainActor in onLine(line) }
            }
        } catch {
            onLine("install error: \(error.localizedDescription)")
        }
        onLine("restarting engine…")
        await backend.restart()
        await refreshHDAsync(using: backend.client)
        onLine("Pocket ready: \(hdInstalled)")
    }

    /// Fetch the voice-cloning weights, then bounce the backend so Pocket reloads
    /// with them. No account and no token: the weights are a CC-BY-4.0 mirror Yap
    /// fetches like any other model file, checksum-verified before use.
    ///
    /// The restart is what makes it take effect — Pocket resolves its config once
    /// at load, so a running engine that started without the weights stays without
    /// them until it reloads.
    func installCloningWeights(onLine: @escaping (String) -> Void) async {
        guard !installingCloning else { return }   // one fetch at a time
        installingCloning = true
        defer { installingCloning = false }
        // BackendClient is a plain struct, so this closure fires on whatever
        // executor the stream resumes on. `onLine` writes @State in the Settings
        // view, so it must land on main — same hop installHD does.
        await backend.client.installCloningWeights { line in
            Task { @MainActor in onLine(line) }
        }
        // Did it actually land? Ask the backend rather than trusting the log text,
        // and await the answer -- refreshHD() spawns a Task and returns before the
        // reply arrives, so reading cloningInstalled straight after it races.
        let installed = await backend.client.engines().pocket?.cloning_installed ?? false
        cloningInstalled = installed
        guard installed else {
            onLine("cloning weights not installed; catalog voices are unaffected")
            return                      // a failed fetch has nothing to reload
        }
        // Pocket resolves its config once at load, so the weights only take effect
        // after a bounce. We can only bounce a backend we own: against a reused one
        // stopAndWait has no handle, start() re-adopts the same process, and cloning
        // would stay off after a 209 MB download with nothing said.
        guard backend.ownsProcess else {
            onLine("cloning installed — restart Yap to start using it")
            return
        }
        await backend.restart()
        refreshHD()
    }

    /// Import an audio file as a Pocket reference voice (converted to a
    /// mono 24 kHz WAV, trimmed to ~20s).
    ///
    /// The name is free-form, so it goes through `VoiceID.slug` before it becomes
    /// a filename or a stored selection: the id ends up in a synth request, where
    /// the backend rejects anything outside `[A-Za-z0-9_-]`. Writing the raw name
    /// produced a voice that was listed and selectable and 400'd on every read.
    /// `onDone` gets the new voice's id once it is saved and selected, or nil
    /// when the import failed, so the Clone sheet can offer a preview.
    func addHDVoice(from src: URL, name: String, onDone: (@MainActor (String?) -> Void)? = nil) {
        guard let safe = VoiceID.slug(name) else {
            status = .error("Voice name needs a letter or number")
            onDone?(nil)
            return
        }
        let dest = hdVoicesDir.appending(path: "\(safe).wav")
        // Security-scoped access has thread affinity: start AND stop must be on
        // the same thread, else the sandbox token leaks. So hold the scope only
        // here on the main actor — copy the picked file to a temp path (fast),
        // release the scope on this same thread — then do the heavy decode off
        // the main actor from the temp copy, which needs no scope.
        let scoped = src.startAccessingSecurityScopedResource()
        let tmp = FileManager.default.temporaryDirectory
            .appending(path: "yap-import-\(UUID().uuidString).bin")
        do {
            try FileManager.default.copyItem(at: src, to: tmp)
        } catch {
            if scoped { src.stopAccessingSecurityScopedResource() }
            status = .error("Voice import failed")
            onDone?(nil)
            return
        }
        if scoped { src.stopAccessingSecurityScopedResource() }
        Task.detached(priority: .userInitiated) {
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                try AudioImport.toReferenceWAV(src: tmp, dest: dest, maxSeconds: 20)
                await MainActor.run {
                    AppState.shared.refreshHD()
                    AppState.shared.prefs.hdVoice = safe
                    onDone?(safe)
                }
            } catch {
                await MainActor.run { AppState.shared.status = .error("Voice import failed"); onDone?(nil) }
            }
        }
    }

    func fetchStarterVoices(onLine: @escaping (String) -> Void) {
        Task {
            do { try await backend.client.fetchStarterVoices { l in Task { @MainActor in onLine(l) } } }
            catch { onLine("error: \(error.localizedDescription)") }
            refreshHD()
            onLine("[refreshed]")
        }
    }

    /// To the Trash, not a real delete: a cloned voice is the user's own
    /// recording, the one thing here nothing can download again.
    func deleteHDVoice(_ id: String) {
        try? FileManager.default.trashItem(at: hdVoicesDir.appending(path: "\(id).wav"), resultingItemURL: nil)
        // Demote here, not in refreshHD(): once the file is gone the id is no longer
        // listed, so refreshHD's cloned-selection guard can never see it.
        let after = Self.selection(afterDeleting: id, current: prefs.hdVoice, voices: hdVoices)
        if after != prefs.hdVoice { prefs.hdVoice = after }
        refreshHD()
    }

    func exportWAV() {
        let text = lastCleaned.isEmpty ? cleanedText(lastCaptured) : lastCleaned
        guard !text.isEmpty else { return }
        let speed = prefs.speed
        let pitch = prefs.pitch
        Task {
            // Same as a read: the backend synthesizes at 1.0 (speech AND pauses
            // unscaled), then playback speed and pitch are applied here.
            guard let raw = try? await backend.client.wav(text: text, voice: activeVoice, speed: 1.0,
                                                          pauseScale: prefs.pauseScale, engine: prefs.engine,
                                                          pitch: pitch / 100),
                  let data = try? await Task.detached(priority: .userInitiated, operation: {
                      try OfflineSpeed.apply(speed: speed, pitchCents: Float(pitch), toWAV: raw)
                  }).value else {
                status = .error("Export failed"); return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "yap.wav"
            panel.allowedContentTypes = [.wav]
            if panel.runModal() == .OK, let url = panel.url {
                try? data.write(to: url)
            }
        }
    }

    private func resetToIdle(after seconds: Double) {
        // Snapshot the exact status this timer is for; only clear it if nothing
        // changed it in the meantime. Cancelling the prior timer covers the
        // resetToIdle-vs-resetToIdle case; the snapshot also covers a different
        // or persistent error set without calling resetToIdle.
        let expected = status
        resetToIdleTask?.cancel()
        resetToIdleTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            guard !Task.isCancelled else { return }
            if status == expected { status = .idle }
        }
    }
}

/// Thread-safe byte tally. The stream callback runs off the main actor, so a
/// plain `var` captured there is a data race.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add(_ k: Int) { lock.lock(); n += k; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
