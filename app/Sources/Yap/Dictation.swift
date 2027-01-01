import AVFoundation
import CoreAudio
import Foundation
import FluidAudio

/// The "ears": native streaming Parakeet ASR on the Apple Neural Engine via
/// FluidAudio. Push-to-talk → live partial transcript (for the HUD) → final
/// text the caller inserts at the cursor.
///
/// This mirrors FluidVoice's real-time path: a true streaming decoder whose
/// partial callback returns the **full running transcript** (all tokens so far),
/// so earlier words self-correct as more context arrives — not a per-chunk
/// fragment. English uses Parakeet EOU "Flash" (160 ms chunks, lowest latency);
/// multilingual uses Nemotron Unified (25 languages). The model loads once and is reused
/// across push-to-talk sessions (reset between them), so there's no per-press
/// reload.
@MainActor
final class Dictation: ObservableObject {

    /// User-facing language choice → the two models behind it.
    enum EngineChoice: String, CaseIterable, Identifiable {
        case english      // Parakeet EOU Flash — real-time English, 160 ms chunks
        case multilingual // Nemotron Unified — 25 languages, 560 ms behind the speaker
        var id: String { rawValue }
        var label: String { self == .english ? "English" : "25 languages (automatic)" }

        /// The streaming model behind the live words. Not `.nemotron560ms`: that one is
        /// English only, and got 95% of the words wrong in other languages.
        func makeLiveModel() -> any StreamingAsrManager {
            switch self {
            case .english: StreamingModelVariant.parakeetEou160ms.createManager()
            case .multilingual:
                StreamingUnifiedAsrManager(config: Self.multilingualLive)
            }
        }
        static let multilingualLive = UnifiedConfig(
            leftFrames: 70, chunkFrames: 2, rightFrames: 5, family: .nemotronMultilingual(.auto))
        var liveModelName: String { self == .english ? "Parakeet Flash" : "Nemotron Unified" }

        /// What the multilingual pair understands, by name.
        static let languages: [String] = NemotronUnifiedLanguage.allCases.filter { $0 != .auto }
            .compactMap { Locale(identifier: "en").localizedString(forLanguageCode: $0.rawValue) }.sorted()
        /// High-accuracy batch model for the final re-transcription on stop —
        /// FluidVoice's two-model design: fast streaming for the live feel, this for
        /// the inserted text. Why these: `docs/agent/ears.md`, *Which model*.
        var finalModel: BatchEar.Model {
            if self == .multilingual { return .v3 }
            return Dictation.probeModel ?? .unified
        }
    }

    enum State: Equatable {
        case idle, loadingModel, listening, finishing, transcribing
        case error(String)
    }

    /// May a model load write `state`?
    ///
    /// No, while a capture session owns it. An engine switch is one click away
    /// in the menu bar and in Settings, and nothing disables it mid-dictation,
    /// so a load can land at any point in a session. Letting it commit
    /// `state = .idle` over a live `.listening` made `stopAndTranscribe`'s
    /// `guard state == .listening` fail, and the user's speech was dropped with
    /// no error shown. `starting` covers the async mic-permission window, where
    /// state is still `.idle` but a session is already coming up.
    ///
    /// Pure and internal so `--selftest` can cover it: the rest of the path
    /// needs a mic and a loaded model.
    /// May the loaded batch model re-transcribe this session's audio?
    ///
    /// Only when it is the version the session was captured under. Both guards
    /// used to compare against the live `engineChoice`, which moves when the
    /// picker does: switching multilingual→English mid-utterance loaded the
    /// English batch model, passed the guard, and ran it over Spanish audio. The
    /// garbage it returned then *overrode* the correct live transcript, because
    /// a non-empty accurate pass always wins. Refusing falls back to the live
    /// text, which is the degradation this path already documents.
    ///
    /// Pure and nonisolated so `--selftest` can cover it.
    nonisolated static func batchModelUsable(loaded: EngineChoice?,
                                             session: EngineChoice?) -> Bool {
        guard let loaded, let session else { return false }
        return loaded == session
    }

    nonisolated static func loadMayWriteState(starting: Bool, state: State) -> Bool {
        if starting { return false }
        switch state {
        case .listening, .finishing, .transcribing: return false
        case .idle, .loadingModel, .error: return true
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var modelReady = false
    @Published var engineChoice: EngineChoice = .english
    /// Live transcript while listening — drives the HUD. Full running transcript,
    /// self-correcting, not a per-chunk fragment.
    @Published private(set) var partial = ""
    /// Rolling high-accuracy preview: the batch model (same one used for the final
    /// pass) re-transcribed over everything captured so far, refreshed ~1/sec while
    /// you talk. The fast streaming `partial` cuts/misses words; this reads at
    /// final-pass quality, so the preview converges to exactly the inserted text.
    /// The HUD prefers this when present, falling back to `partial` otherwise.
    @Published private(set) var refined = ""
    @Published private(set) var lastFinal = ""

    private var manager: (any StreamingAsrManager)?
    /// The manager ONE capture session is bound to, held for its whole life.
    /// `manager` is a slot the engine picker can swap at any moment; the pump,
    /// the reset and the final flush must all be the same instance, so the
    /// session captures it once at `beginCapture` and `stopAndTranscribe` reads
    /// it back from here rather than re-reading the slot.
    private var sessionManager: (any StreamingAsrManager)?
    /// The batch-model version this session's audio belongs to, captured with
    /// `sessionManager`. `engineChoice` is live and moves under a session, so the
    /// batch guards key on this instead.
    private var sessionChoice: EngineChoice?
    private let audio = AVAudioEngine()
    private var pump: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?   // supersedable engine load (last wins)
    // Render-thread → actor handoff. nonisolated so the mic tap (any thread)
    // can enqueue without touching main-actor state.
    private nonisolated let pending = BufferQueue()

    // Full-utterance audio kept for the accurate final pass (`BatchEar`
    // batch over everything you said), plus the loaded batch model.
    private nonisolated let recorder = BufferQueue()
    private var captureFormat: AVAudioFormat?
    @Published private var finalASR: BatchEar?
    private var finalLoadedFor: EngineChoice?
    private var liveLoadedFor: EngineChoice?
    /// Is the live model of the language now chosen loaded? `modelReady` stays true through
    /// a switch, for the model that is still in place.
    var liveReady: Bool { Self.liveReady(modelReady: modelReady, loaded: liveLoadedFor, chosen: engineChoice) }
    nonisolated static func liveReady(modelReady: Bool, loaded: EngineChoice?, chosen: EngineChoice) -> Bool {
        modelReady && loaded == chosen
    }
    var typingReady: Bool { finalASR != nil && finalLoadedFor == engineChoice }
    /// The model that writes the inserted text: the one loaded, which can be the older
    /// one while an update downloads, else the one this language will load.
    var typingModel: BatchEar.Model {
        finalLoadedFor == engineChoice ? finalASR?.model ?? engineChoice.finalModel : engineChoice.finalModel
    }
    private var finalTask: Task<Void, Never>?   // tracked final-pass (v2/v3) warm-up
    private var refineTask: Task<Void, Never>?  // rolling accurate-preview loop
    /// Bumped per capture session to reject stale preview writes.
    private var session = 0
    /// A finished preview plus token times. Token times locate an overlapping
    /// final segment; loudness never decides whether the ending is complete.
    /// `text` and `timings` are from `head` on.
    private var settled: (text: String, frames: Int, timings: [TokenTiming], head: DictationTail.Plan?)?
    /// Once a pass covers this many seconds, its older part is finished with and
    /// later passes start after it. That keeps every pass, and the stop, as quick in
    /// the tenth minute as in the first.
    static let headAfter = 30.0
    /// How much before the end stays open to correction when that happens.
    static let headKeep = 12.0
    /// Longest recording kept for the accurate text. A bound on memory (48 kHz mono
    /// is 11 MB a minute) for a mic left open, not on how long someone may talk.
    static let maxRecordingSeconds = 20.0 * 60
    /// How the last stop got its text, and how long it took. For the log and
    /// `--dictstop`.
    private(set) var lastStop = ""
    /// Where the last stop's time went, in ms: the capture window, draining the
    /// audio pump, waiting on a preview pass already running, and the final
    /// decode. They add up to the stop's total. For the log and #95.
    private(set) var lastStopPhases: (window: Double, pump: Double, previewWait: Double, decode: Double) = (0, 0, 0, 0)
    /// How long each preview pass of this session took, in ms.
    private var previewPassMs: [Double] = []
    /// Probe control: always run the full final pass (the pre-reuse behaviour).
    static var forceFinalPass = false
    /// A probe session feeds audio itself; there is no mic tap to tear down.
    private var simulated = false
    /// A short post-press window catches a word still reaching the mic tap.
    /// Bounded independently of ASR latency; the mic is closed before decoding.
    static let captureFinishSeconds = 0.6
    /// The window ends early when the speaker had already stopped: the recording
    /// reaches at least this far past the press, and its last `finishedQuiet` seconds
    /// are quiet. Loudness only shortens this wait. Everything captured is decoded,
    /// and when it cannot tell speech from the room the whole window is kept.
    static let captureFinishMinimum = 0.15
    static let finishedQuiet = 0.35
    /// Probe control: reproduce the immediate mic cutoff.
    static var immediateStop = false
    private var captureGate: DictationCaptureGate?
    /// For the log: when this session was asked for, when the mic was running, and
    /// which mic. Words lost at the start are inside the first two.
    private var pressedAt: Date?
    private var micOpenAt: Date?
    private var micName = ""
    /// Skipped phrases put back this session, previews included, for the log.
    private var phrasesRepaired = 0
    /// Why the last batch pass gave no text, for the log.
    private var finalPassMiss = ""
    private(set) var lastStopCapturedFrames = 0

    var isListening: Bool { state == .listening }

    /// How loud the last tenth of a second was, 0...1, for the bars in the HUD.
    /// Read on demand and never published: it changes many times a second.
    var loudness: CGFloat {
        guard state == .listening, let db = recorder.lastLevels(10).map(\.db).max() else { return 0 }
        return CGFloat(min(1, max(0, (db + 55) / 40)))   // -55 dB is a quiet room, -15 a raised voice
    }

    /// Has the speaker finished? True once speech was heard and the last `seconds`
    /// of the recording are quiet. For callers with no hotkey to press (the agent
    /// API's `/listen`). It only decides WHEN to stop; the stop itself is
    /// `stopAndTranscribe`, which decodes through the last captured frame, so a
    /// quiet last word is still in the text. When loudness cannot separate speech
    /// from the room (`SpeechGate.threshold` nil) this stays false and the caller's
    /// time limit ends the session instead: never a guess.
    func speakerFinished(silence seconds: Double) -> Bool {
        SpeechGate.endedBySilence(recorder.levels, frames: recorder.frameCount,
                                  rate: captureFormat?.sampleRate ?? 16_000, silence: seconds)
    }

    /// The recorder hit its cap (`maxRecordingSeconds`): nothing more is kept for the final pass.
    var recorderFull: Bool { recorder.overflowed }

    /// Switch/load the dictation engine, superseding any in-flight load so the
    /// LAST selection wins. Use this from the UI (picker, retry, download) rather
    /// than spawning ad-hoc `Task { await loadModel(...) }`, which would race.
    func requestLoad(_ choice: EngineChoice) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in await self?.loadModel(choice) }
    }

    /// Like `requestLoad` but awaits completion — for callers that must wait
    /// (bootstrap warm-up, toggle's lazy load). Still tracked in `loadTask`, so a
    /// model delete can cancel it.
    func loadModelAwaiting(_ choice: EngineChoice) async {
        loadTask?.cancel()
        let task: Task<Void, Never> = Task { [weak self] in await self?.loadModel(choice) }
        loadTask = task
        await task.value
    }

    /// Download (first time) + load the streaming model for the chosen engine.
    /// Loaded once and reused — startListening only reset()s it. Concurrent calls
    /// for different engines are safe: `engineChoice` records the latest request,
    /// and a load only commits if it still matches it (else it's stale, discarded).
    /// Private: external callers use `requestLoad` (fire-and-forget) or
    /// `loadModelAwaiting` (tracked + awaited) so every load lands in `loadTask`.
    private func loadModel(_ choice: EngineChoice) async {
        // Already loading this same engine — don't kick off a duplicate concurrent
        // load (e.g. startListening fires while a load is mid-flight). A switch to a
        // *different* engine still proceeds (engineChoice differs).
        if state == .loadingModel, engineChoice == choice { return }
        if modelReady, engineChoice == choice, manager != nil { return }
        // Record the latest request up front so a superseding switch is detectable
        // after each await; the picker also reflects the new selection immediately.
        engineChoice = choice
        Prefs.shared.dictationEngine = choice.rawValue
        if Dictation.loadMayWriteState(starting: starting, state: state) { state = .loadingModel }
        do {
            let mgr = choice.makeLiveModel()
            try await mgr.loadModels()
            // A newer switch superseded this load while it ran — discard it.
            guard !Task.isCancelled, engineChoice == choice else { return }
            // The callback fires with the full running transcript on each new
            // token — drive the HUD straight from it.
            await mgr.setPartialTranscriptCallback { [weak self] text in
                Task { @MainActor in self?.partial = text }
            }
            // Re-check cancellation too: a model delete during the await above
            // cancels this task, and without this guard the resumed task would
            // re-install a manager for files that were just deleted.
            guard !Task.isCancelled, engineChoice == choice else { return }
            manager = mgr
            liveLoadedFor = choice   // before the published one, so views read the pair
            modelReady = true
            // Swapping the slot mid-session is harmless — the session holds its
            // own instance in `sessionManager` — but the state must not move.
            if Dictation.loadMayWriteState(starting: starting, state: state) { state = .idle }
            // Warm the high-accuracy final-pass model in the background so it's
            // ready by the time you stop talking. Best-effort, and tracked so a
            // later engine switch or a model delete can cancel it.
            finalTask?.cancel()
            finalTask = Task { [weak self] in await self?.loadFinalModel(for: choice) }
        } catch is CancellationError {
            return   // superseded by a newer switch — not a real failure
        } catch {
            // A cancelled URLSession/load can surface as a non-CancellationError;
            // ignore it too, and only surface a failure for the live selection so
            // a stale load can't stamp a false error over the new engine's state.
            guard !Task.isCancelled, engineChoice == choice else { return }
            modelReady = false
            if Dictation.loadMayWriteState(starting: starting, state: state) {
                state = .error("Model load failed: \(error.localizedDescription)")
            }
        }
    }

    /// Probe-only (`YAP_BATCH_MODEL=v2`): measure another English model.
    nonisolated static let probeModel = ProcessInfo.processInfo.environment["YAP_BATCH_MODEL"].flatMap(BatchEar.Model.init)

    /// Load the batch model that re-transcribes the utterance on stop. Best-effort:
    /// until it is ready, the live streaming transcript is used as it is.
    private func loadFinalModel(for choice: EngineChoice) async {
        let wanted = choice.finalModel
        if finalLoadedFor == choice, finalASR?.model == wanted { return }
        // An update brings a new model to download. The one already on disk does the
        // work until it lands, and keeps doing it when there is no network.
        if wanted == .unified, !wanted.onDisk, BatchEar.Model.v2.onDisk {
            await installFinalModel(.v2, for: choice, download: false)
        }
        guard !Task.isCancelled else { return }
        await installFinalModel(wanted, for: choice, download: true)
    }

    private func installFinalModel(_ model: BatchEar.Model, for choice: EngineChoice, download: Bool) async {
        do {
            let ear = try await BatchEar.load(model, download: download)
            // The user may have switched engines (or this task was cancelled by a
            // delete) while it loaded: don't install a now-stale model.
            guard !Task.isCancelled, engineChoice == choice else { return }
            finalLoadedFor = choice   // before the published one, so views read the pair
            finalASR = ear
        } catch {
            Log.write("dictation: \(model.rawValue) did not load: \(error.localizedDescription)")
        }
    }

    /// Start mic capture and live streaming (asks Microphone permission once).
    private var starting = false
    /// Identifies the start-up in flight. `cancelStart()` moves it on, and every
    /// await in `startListening` checks it before going further, so a start that
    /// was given up on can never open the microphone later.
    private var startToken = 0

    /// Probe-only (`--apitest`): stand-ins for the two things a headless probe must
    /// not do, ask macOS for the Microphone and open it.
    nonisolated(unsafe) static var micAccess: (@escaping @Sendable (Bool) -> Void) -> Void = { done in
        AVCaptureDevice.requestAccess(for: .audio, completionHandler: done)
    }
    nonisolated(unsafe) static var captureOpener: ((Dictation) throws -> Void)?

    /// `pressed`: when the user asked, so the log can say how much later the mic opened.
    /// `onOpen` runs once the mic is recording.
    func startListening(pressed: Date = Date(), onOpen: @escaping @MainActor () -> Void = {},
                        shouldCapture: @escaping @MainActor () -> Bool = { true }) {
        // `starting` blocks a second press during the async permission window —
        // state stays .idle until the callback, so without this two quick presses
        // would each begin capture and orphan a pump.
        guard !starting, modelReady, state == .idle, let manager else { return }
        // Bind the choice HERE, with the manager, not after the await below. The
        // picker stays live through the permission window, so reading it in the
        // callback could pair the new engine's batch model with the old engine's
        // streaming manager — the wrong-language final pass this whole change
        // exists to prevent.
        let choice = engineChoice
        starting = true
        startToken += 1
        let token = startToken
        Dictation.micAccess { granted in
            Task { @MainActor in
                // Given up on while the permission prompt sat open (the user took
                // minutes to answer): the canceller already cleared `starting`, and
                // a late "yes" must not open a microphone nobody is showing.
                guard token == self.startToken else { return }
                defer { if token == self.startToken { self.starting = false } }
                guard granted else { self.state = .error("Microphone access denied"); return }
                do {
                    try await manager.reset()
                    guard token == self.startToken else { return }   // cancelled during the reset
                    guard shouldCapture() else { self.cancelStart(); return }
                    self.beginSession()
                    self.pressedAt = pressed
                    if let open = Dictation.captureOpener { try open(self) }
                    else { try self.beginCapture(into: manager) }
                    self.sessionManager = manager   // bind for the whole session
                    self.sessionChoice = choice
                    self.state = .listening
                    self.startRefineLoop()      // accurate preview, layered over streaming
                    onOpen()
                } catch {
                    self.state = .error("Mic start failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Give up on a start that has not finished. Safe at any moment: a start that
    /// already completed is left alone (the caller then stops the session as usual).
    func cancelStart() {
        startToken += 1
        starting = false
    }

    /// Stop capture, flush, and return the final transcript (nil if empty).
    ///
    /// Keep the accurate head and decode an overlapping final segment, including
    /// every captured frame through stop. Never infer final coverage from
    /// loudness: a quiet word or a short syllable can look like noise/a key click.
    /// With no safe boundary (or no preview), decode the full recording.
    @discardableResult
    func stopAndTranscribe(onCaptureClosed: @MainActor () -> Void = {}) async -> String? {
        // The session's own instance, not the slot: an engine switch during the
        // read may already have replaced `manager` with one that never saw this
        // audio, which flushed an empty transcript over real speech.
        guard state == .listening, let manager = sessionManager else { return nil }
        defer { sessionManager = nil; sessionChoice = nil }
        let t0 = Date()
        // Flip state first: a second press during the awaits below must not start
        // another stop, and a preview pass finishing now must not publish.
        state = .finishing
        captureGate?.finish(until: .now.advanced(by: .seconds(Self.immediateStop ? 0 : Self.captureFinishSeconds)))
        // Stop scheduling preview passes while keeping capture + streaming alive
        // briefly. An already-running preview can finish during this window.
        refineTask?.cancel()
        if !Self.immediateStop {
            let rate = captureFormat?.sampleRate ?? 16_000
            let enough = recorder.frameCount + Int(Self.captureFinishMinimum * rate)
            while Date().timeIntervalSince(t0) < Self.captureFinishSeconds {
                try? await Task.sleep(nanoseconds: 20_000_000)
                let frames = recorder.frameCount
                guard frames >= enough else { continue }
                let levels = recorder.recentLevels
                if let th = SpeechGate.threshold(levels),
                   SpeechGate.silent(levels, from: frames - Int(Self.finishedQuiet * rate), to: frames, threshold: th) { break }
            }
        }
        // Close admission atomically with queue writes. No late tap callback may
        // change the recording after we snapshot it or enter the next session.
        captureGate?.close()
        state = .transcribing
        // Stopping the device takes ~80 ms and nothing below needs it: the gate is
        // shut. Awaited before this returns, so the next session finds it stopped.
        let device = simulated ? nil : EngineBox(engine: audio)
        let teardown = Task.detached(priority: .userInitiated) {
            guard let device else { return }
            device.engine.inputNode.removeTap(onBus: 0)
            device.engine.stop()
        }
        // Confirm the mic cutoff now, without waiting for pump/ASR work. The
        // cue cannot enter the recording because admission and the tap are closed.
        onCaptureClosed()
        let tClosed = Date()
        // Await the pump's actual termination — cancel() alone doesn't wait, and
        // a still-running append/process would race finish() on the same actor.
        pump?.cancel()
        await pump?.value
        pump = nil

        let overflowed = recorder.overflowed
        let total = recorder.frameCount
        lastStopCapturedFrames = total
        let rate = captureFormat?.sampleRate ?? 16_000
        // Cancel the loop, but let its active decode finish before using finalASR.
        // Its result may give us a newer, shorter final segment.
        refineTask?.cancel()
        let tWait = Date()
        await refineTask?.value
        refineTask = nil
        let tDecode = Date()
        let levels = recorder.levels
        let recorded = recorder.drain()
        var accurate: String?
        var path = "final pass"
        if !overflowed {
            if !Dictation.forceFinalPass, let s = settled {
                let from = s.head?.start ?? 0
                // A seam that does not match is tried again further back before
                // paying for everything since the head.
                for keep in [6.0, 10.0] {
                    guard let plan = DictationTail.plan(text: s.text, timings: s.timings,
                                                        covered: Double(s.frames) / rate - from, keep: keep),
                          let tail = await runFinalPass(recorded, from: Int((from + plan.start) * rate)),
                          let ending = plan.finish(tail),
                          let joined = DictationTail.join(s.head, ending) else { continue }
                    accurate = joined
                    path = "final segment"
                    break
                }
                if accurate == nil, let head = s.head,
                   let tail = await runFinalPass(recorded, from: Int(head.start * rate)),
                   let joined = head.finish(tail) {
                    accurate = joined
                    path = "final pass"
                }
            }
            if accurate == nil { accurate = await runFinalPass(recorded) }
        }
        lastStopPhases = (tClosed.timeIntervalSince(t0) * 1000, tWait.timeIntervalSince(tClosed) * 1000,
                          tDecode.timeIntervalSince(tWait) * 1000, Date().timeIntervalSince(tDecode) * 1000)
        await teardown.value
        do {
            var text: String
            if let accurate, !accurate.isEmpty {
                _ = pending.drain()   // the live stream isn't needed; don't leak it into the next session
                text = accurate
            } else {
                // Feed anything still queued, then finish the live stream.
                for b in pending.drain() { try? await manager.appendAudio(b) }
                try? await manager.processBufferedAudio()
                text = try await manager.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                path = "live stream"
            }
            if Prefs.shared.removeFillers { text = Fillers.clean(text) }
            let passes = previewPassMs
            lastStop = String(format: "%@ in %.0f ms (%.1fs of audio; window %.0f, pump %.0f, preview wait %.0f, decode %.0f ms; %d preview passes, last %.0f, max %.0f ms; phrases repaired %d)",
                              path, Date().timeIntervalSince(t0) * 1000, Double(total) / rate,
                              lastStopPhases.window, lastStopPhases.pump, lastStopPhases.previewWait, lastStopPhases.decode,
                              passes.count, passes.last ?? 0, passes.max() ?? 0, phrasesRepaired)
            Log.write("dictation stop: \(lastStop)")
            logCapture(levels: levels, text: text, closed: tClosed, overflowed: overflowed, usedLive: path == "live stream")
            lastFinal = text
            partial = ""
            refined = ""
            state = .idle
            return text.isEmpty ? nil : text
        } catch {
            Log.write("dictation failed: \(error.localizedDescription) (batch: \(finalPassMiss))")
            state = .error("Transcription failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// One line per dictation about the sound itself, so a miss can be told apart:
    /// mic opened late, mic silent, too quiet, or heard and misread. No words in it.
    private func logCapture(levels: [SpeechGate.Level], text: String, closed: Date, overflowed: Bool, usedLive: Bool) {
        func after(_ d: Date?) -> String {
            guard let pressedAt, let d else { return "?" }
            return String(format: "%.0f", d.timeIntervalSince(pressedAt) * 1000)
        }
        let dbs = levels.map(\.db).sorted()
        let peak = dbs.last ?? -120, floor = dbs.isEmpty ? -120 : dbs[dbs.count / 20]
        let speech = SpeechGate.threshold(levels).map { th in
            String(format: "%.1fs", Double(levels.filter { $0.db >= th }.count) / 100)
        } ?? "unclear"
        var line = "dictation capture: mic open \(after(micOpenAt)) ms after the press, first sound buffer \(after(captureGate?.firstWrite)) ms"
        // Far less sound than time means the mic went away mid-dictation.
        if let micOpenAt { line += String(format: "; %.1fs of sound in %.1fs", Double(levels.count) / 100, closed.timeIntervalSince(micOpenAt)) }
        line += String(format: "; peak %.0f dB, room %.0f dB, speech ", peak, floor) + speech
        line += "; \(DictationMeasure.words(text).count) words; \(Int(captureFormat?.sampleRate ?? 0)) Hz \(captureFormat?.channelCount ?? 0) ch, \(micName)"
        if usedLive { line += "; live text used: " + (overflowed ? "over the recording limit" : finalPassMiss.isEmpty ? "no batch text" : finalPassMiss) }
        Log.write(line)
    }

    /// The system's input device, by name.
    private static func defaultInputName() -> String {
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr else { return "?" }
        a.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &name) == noErr, let name else { return "?" }
        return name.takeRetainedValue() as String
    }

    /// Decode a recording or its final slice with the high-accuracy batch model.
    /// Returns nil (→ caller keeps the live text) if the model isn't loaded, the
    /// audio is empty, or anything throws.
    private func runFinalPass(_ buffers: [AVAudioPCMBuffer], from frame: Int = 0) async -> String? {
        // Only trust the batch model if it is the one THIS session was captured
        // under — not merely the currently-selected engine, which the picker can
        // move mid-session.
        guard let finalASR,
              Dictation.batchModelUsable(loaded: finalLoadedFor, session: sessionChoice),
              !buffers.isEmpty else {
            finalPassMiss = buffers.isEmpty ? "nothing recorded" : "batch model not ready"
            return nil
        }
        let combined = await Task.detached(priority: .userInitiated) {
            BufferQueue.concat(buffers, from: frame).map(SendableBufferBox.init)
        }.value
        guard let combined = combined?.buffer else { finalPassMiss = "audio could not be joined"; return nil }
        do {
            let result = try await DictationHoles.transcribe(combined, with: finalASR)
            let text = result.text
            if result.filled > 0 { phrasesRepaired += result.filled }
            if text.isEmpty { finalPassMiss = "batch heard no words" }
            return text
        } catch {
            finalPassMiss = "batch error: \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: - rolling accurate preview

    /// Start the loop that publishes `refined` while listening. Cancelled on stop.
    private func startRefineLoop() {
        // Chain on any previous task: two passes must never share `finalASR`.
        let prior = refineTask
        prior?.cancel()
        refineTask = Task { [weak self] in
            await prior?.value
            await self?.refineLoop()
        }
    }

    /// Periodically re-transcribe everything captured so far with the high-accuracy
    /// batch model and publish it as `refined`, so the HUD reads at final-pass
    /// quality instead of the lossy streaming `partial`. Sequential — each pass
    /// awaits the previous, so it self-throttles: short utterances refresh ~1/sec,
    /// longer ones as fast as the decode allows (no overlap, no pile-up).
    ///
    /// Two rules make the last pass usable as the final text on stop:
    /// - A pause (`SpeechGate.pause` of trailing silence) starts a pass right away
    ///   instead of at the next 0.8s tick, so the pass that hears your last word is
    ///   usually done by the time you press stop.
    /// - Silence alone never starts a pass: the previous one already holds every
    ///   word, and an idle model is one stop never has to wait for.
    private func refineLoop() async {
        let mySession = session
        var lastFrames = 0               // frames the previous pass heard
        var head: DictationTail.Plan?    // what is finished with (`headAfter`)
        var fallback: DictationTail.Plan?? = nil   // the head before it, until the new one has joined once
        var nextDue = Date().addingTimeInterval(0.8)
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { break }
            guard state == .listening, session == mySession else { break }
            // Past the recorder cap (a very long hold) we can't re-transcribe
            // the whole utterance any more — drop `refined` so the HUD falls back to
            // the live streaming `partial` for the tail instead of freezing on stale
            // text. (The final pass on stop is skipped past the cap too.)
            // Overflow latches on for the rest of the session, so stop the loop
            // (don't spin) — the HUD falls back to the live partial.
            if recorder.overflowed { if !refined.isEmpty { refined = "" }; break }
            // Need the accurate model, matching the engine THIS session started on.
            // Otherwise leave the streaming `partial` to drive the HUD.
            guard let finalASR,
                  Dictation.batchModelUsable(loaded: finalLoadedFor, session: sessionChoice)
            else { continue }
            // Cheap frame count on the main actor for the gates; the expensive
            // snapshot + concat (a memcpy of the whole utterance) runs off-main so a
            // long hold can't stutter the UI.
            let frames = recorder.frameCount
            let rate = captureFormat?.sampleRate ?? 16_000
            // Skip until there's roughly a sentence's worth, and only when new audio
            // has arrived since the last pass.
            guard Double(frames) / rate >= 0.8, frames > lastFrames else { continue }
            let levels = recorder.recentLevels
            let th = SpeechGate.threshold(levels)   // nil: can't tell, treat as speech
            if let th, lastFrames > 0,
               SpeechGate.silent(levels, from: lastFrames - Int(SpeechGate.edgeMargin * rate),
                                 to: frames, threshold: th) { continue }
            let paused = th.map {
                SpeechGate.silent(levels, from: frames - Int(SpeechGate.pause * rate), to: frames, threshold: $0)
            } ?? false
            guard paused || Date() >= nextDue else { continue }
            let rec = recorder
            // The result is a freshly-allocated, unshared buffer; wrap it so the
            // unchecked-Sendable assertion stays contained to this handoff instead
            // of retroactively conforming the framework type.
            let from = head?.start ?? 0
            let snap = await Task.detached(priority: .userInitiated) { () -> (SendableBufferBox?, Int) in
                let s = rec.snapshot()
                return (BufferQueue.concat(s.buffers, from: Int(from * rate)).map(SendableBufferBox.init), s.frames)
            }.value
            guard let combined = snap.0?.buffer, session == mySession else { continue }
            let passStart = Date()
            let result = try? await DictationHoles.transcribe(combined, with: finalASR)
            // This pass may finish after stop, even after the next session began:
            // only its own session may use it.
            guard session == mySession else { break }
            previewPassMs.append(Date().timeIntervalSince(passStart) * 1000)
            lastFrames = snap.1
            nextDue = Date().addingTimeInterval(0.8)
            guard let result else { continue }
            if result.filled > 0 { phrasesRepaired += result.filled }
            let txt = result.text
            // Recorded even when stop landed during the decode: stop may be waiting
            // on exactly this pass.
            guard let joined = DictationTail.join(head, txt) else {
                // The new head's seam was not heard again: go back to the one before.
                if let before = fallback { head = before; fallback = nil; lastFrames = 0 }
                continue
            }
            let timings = result.timings
            settled = (txt, snap.1, timings, head)
            guard !Task.isCancelled, state == .listening else { break }
            if !joined.isEmpty { refined = joined }
            fallback = nil
            let covered = Double(snap.1) / rate - from
            if covered >= Self.headAfter,
               let next = DictationTail.advance(head, text: txt, timings: timings, covered: covered, keep: Self.headKeep) {
                fallback = .some(head)
                head = next
            }
        }
    }

    func clearError() { if case .error = state { state = .idle } }

    /// Surface a transient message in the HUD (reuses the error display channel,
    /// e.g. "copied — grant Accessibility to paste"). Cleared by `clearError`.
    func note(_ message: String) { state = .error(message) }

    // MARK: - on-disk model management (for the Models settings tab)

    /// Where FluidAudio caches downloaded ASR models.
    nonisolated static var modelsDirOnDisk: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    nonisolated static var modelsPresentOnDisk: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: modelsDirOnDisk.path))?.isEmpty == false
    }

    /// Remove the on-disk models and unload — next dictation re-downloads.
    func deleteModelsFromDisk() {
        // Cancel any in-flight loads first (streaming + final-pass), or one could
        // finish and re-create the models right after we delete them.
        loadTask?.cancel()
        loadTask = nil
        finalTask?.cancel()
        finalTask = nil
        refineTask?.cancel()
        refineTask = nil
        manager = nil
        finalASR = nil
        finalLoadedFor = nil
        modelReady = false
        if case .error = state {} else { state = .idle }
        // The models are hundreds of MB — remove them off the main thread so the
        // UI doesn't freeze. In-memory refs are already released above.
        let dir = Self.modelsDirOnDisk
        Task.detached { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: - capture

    /// Reset everything one capture session owns.
    private func beginSession() {
        session += 1
        settled = nil
        previewPassMs = []
        phrasesRepaired = 0
        pressedAt = nil
        micOpenAt = nil
        micName = ""
        finalPassMiss = ""
        captureGate?.close()
        captureGate = nil
        partial = ""
        refined = ""
        _ = recorder.drain()   // clear last session's audio
        _ = pending.drain()
    }

    /// Where captured audio goes: the live stream and the recorder. Called from
    /// the mic tap's thread, so it touches only the thread-safe queues.
    private func makeFeed(format: AVAudioFormat) -> @Sendable (AVAudioPCMBuffer) -> Void {
        let queue = pending
        let rec = recorder
        // Bounded so a mic left open can't exhaust memory. Past the cap the live
        // transcript still works; only the accurate pass is skipped.
        let maxRecFrames = Int(format.sampleRate * Self.maxRecordingSeconds)
        let gate = DictationCaptureGate()
        captureGate = gate
        return { buf in
            // Copy once: the tap's buffer is only valid for this callback. The
            // same copy feeds the live stream (drained continuously) and the
            // recorder (kept whole, bounded, for the final pass) — both read-only.
            if let copy = BufferQueue.copy(buf) {
                gate.whileOpen { queue.push(copy); rec.pushCapped(copy, maxFrames: maxRecFrames) }
            }
        }
    }

    /// Probe-only (`--dictstop`): a session fed by the caller instead of the mic,
    /// through the same queues, pump, preview loop and stop path.
    func startSimulated(format: AVAudioFormat) async throws -> @Sendable (AVAudioPCMBuffer) -> Void {
        guard modelReady, state == .idle, let manager else { throw CancellationError() }
        try await manager.reset()
        beginSession()
        simulated = true
        captureFormat = format
        startPump(into: manager)
        sessionManager = manager
        sessionChoice = engineChoice
        state = .listening
        startRefineLoop()
        return makeFeed(format: format)
    }

    /// Probe-only (`--uishot`): show a state without a microphone or a model.
    func pose(_ s: State, partial text: String = "", last: String = "") { state = s; partial = text; lastFinal = last }

    /// Probe-only: wait for the batch model's background load.
    func awaitFinalModel() async { await finalTask?.value }

    private func beginCapture(into manager: any StreamingAsrManager) throws {
        simulated = false
        let input = audio.inputNode
        // Clear any tap left behind by a previous failed start — installing a
        // second tap on the same bus crashes.
        input.removeTap(onBus: 0)
        let format = input.inputFormat(forBus: 0)
        captureFormat = format
        let feed = makeFeed(format: format)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buf, _ in feed(buf) }
        audio.prepare()
        try audio.start()
        micOpenAt = Date()
        micName = Self.defaultInputName()
        startPump(into: manager)
    }

    private func startPump(into manager: any StreamingAsrManager) {
        let queue = pending
        pump?.cancel()   // never leave a prior pump running on a new capture
        // Pump loop: drain copied buffers into the actor and process chunks so
        // partials keep flowing. appendAudio accepts any format (resamples to
        // 16 kHz internally).
        pump = Task.detached {
            while !Task.isCancelled {
                let bufs = queue.drain()
                for b in bufs { try? await manager.appendAudio(b) }
                if !bufs.isEmpty { try? await manager.processBufferedAudio() }
                // do/catch (not try?) so cancellation breaks the loop immediately
                // instead of running one more full iteration after cancel.
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { break }
            }
        }
    }
}

/// Hands the capture engine to the one task that stops it; the session awaits that
/// task before anything else touches the engine.
private struct EngineBox: @unchecked Sendable { let engine: AVAudioEngine }

/// Wraps a freshly-allocated, unshared `AVAudioPCMBuffer` so it can be returned
/// from a detached task to the main actor without retroactively conforming the
/// non-Sendable framework type. The buffer is read-only after creation.
private struct SendableBufferBox: @unchecked Sendable { let buffer: AVAudioPCMBuffer }

/// Thread-safe FIFO handoff of mic buffers from the render thread to the ASR
/// pump task.
final class BufferQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AVAudioPCMBuffer] = []
    private var frames = 0
    private var overflowedFlag = false
    private var levelLog: [SpeechGate.Level] = []

    func push(_ b: AVAudioPCMBuffer) { lock.lock(); items.append(b); lock.unlock() }

    /// Push only while under a frame budget. Past it, set the overflow flag and
    /// stop accumulating — bounds memory for the (optional) final pass on a very
    /// long hold; the live transcript is unaffected.
    func pushCapped(_ b: AVAudioPCMBuffer, maxFrames: Int) {
        let dbs = SpeechGate.windowDBs(b)   // outside the lock: it reads every sample
        let win = max(Int(b.format.sampleRate / 100), 1)
        lock.lock()
        if frames >= maxFrames { overflowedFlag = true }
        else {
            for (k, db) in dbs.enumerated() {
                levelLog.append(.init(endFrame: frames + min((k + 1) * win, Int(b.frameLength)), db: db))
            }
            items.append(b); frames += Int(b.frameLength)
        }
        lock.unlock()
    }

    /// The last minute of `levels`: enough to judge the room, and a cost that does
    /// not grow with the recording (it is read ten times a second).
    var recentLevels: [SpeechGate.Level] { lock.lock(); defer { lock.unlock() }; return Array(levelLog.suffix(6000)) }

    func lastLevels(_ n: Int) -> [SpeechGate.Level] { lock.lock(); defer { lock.unlock() }; return Array(levelLog.suffix(n)) }

    /// 10 ms loudness of everything pushed with `pushCapped`, in order.
    var levels: [SpeechGate.Level] { lock.lock(); defer { lock.unlock() }; return levelLog }

    var overflowed: Bool { lock.lock(); defer { lock.unlock() }; return overflowedFlag }

    /// Current frame count alone — cheap gate for the preview loop, so it can read
    /// length on the main actor without copying the buffer array.
    var frameCount: Int { lock.lock(); defer { lock.unlock() }; return frames }

    /// Copy the current buffers + frame count WITHOUT draining — for the rolling
    /// accurate preview, which re-reads the growing audio while capture keeps
    /// appending. Buffers are already immutable deep-copies, so sharing refs is safe.
    func snapshot() -> (buffers: [AVAudioPCMBuffer], frames: Int) {
        lock.lock(); defer { lock.unlock() }
        return (items, frames)
    }

    func drain() -> [AVAudioPCMBuffer] {
        lock.lock()
        let out = items; items.removeAll(keepingCapacity: true)
        frames = 0; overflowedFlag = false; levelLog.removeAll(keepingCapacity: true)
        lock.unlock()
        return out
    }

    /// Concatenate same-format buffers into one (for the batch final pass).
    static func concat(_ bufs: [AVAudioPCMBuffer], from frame: Int = 0) -> AVAudioPCMBuffer? {
        guard let first = bufs.first else { return nil }
        let format = first.format
        let available = bufs.reduce(0) { $0 + Int($1.frameLength) }
        guard frame >= 0, frame < available else { return nil }
        let total = AVAudioFrameCount(available - frame)
        var skip = frame
        guard total > 0, let dst = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: total) else { return nil }
        let channels = Int(format.channelCount)
        // Interleaved formats expose a single plane holding frames*channels
        // samples; non-interleaved expose one plane per channel. Copy per plane
        // so we never index a channel pointer that doesn't exist.
        let interleaved = format.isInterleaved
        let planes = interleaved ? 1 : channels
        var offset = 0   // per-plane sample offset
        for b in bufs {
            guard b.format == format else { return nil }   // mismatched layout → bail, don't OOB
            let drop = min(skip, Int(b.frameLength))
            skip -= drop
            let count = Int(b.frameLength) - drop
            if count == 0 { continue }
            let sourceOffset = interleaved ? drop * channels : drop
            let perPlane = interleaved ? count * channels : count
            if let s = b.floatChannelData, let d = dst.floatChannelData {
                for p in 0..<planes { memcpy(d[p] + offset, s[p] + sourceOffset, perPlane * MemoryLayout<Float>.size) }
            } else if let s = b.int16ChannelData, let d = dst.int16ChannelData {
                for p in 0..<planes { memcpy(d[p] + offset, s[p] + sourceOffset, perPlane * MemoryLayout<Int16>.size) }
            } else {
                return nil
            }
            offset += perPlane
        }
        dst.frameLength = total
        return dst
    }

    /// Deep-copy a tap buffer so it stays valid past the callback.
    static func copy(_ src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let dst = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: src.frameLength) else { return nil }
        dst.frameLength = src.frameLength
        let frames = Int(src.frameLength)
        let channels = Int(src.format.channelCount)
        // See concat: one plane (interleaved) vs one per channel.
        let interleaved = src.format.isInterleaved
        let planes = interleaved ? 1 : channels
        let perPlane = interleaved ? frames * channels : frames
        if let s = src.floatChannelData, let d = dst.floatChannelData {
            for p in 0..<planes { memcpy(d[p], s[p], perPlane * MemoryLayout<Float>.size) }
        } else if let s = src.int16ChannelData, let d = dst.int16ChannelData {
            for p in 0..<planes { memcpy(d[p], s[p], perPlane * MemoryLayout<Int16>.size) }
        } else {
            return nil
        }
        return dst
    }
}

/// Loudness only schedules preview work while listening. It never decides
/// whether the final transcript is complete: quiet speech can resemble noise.
enum SpeechGate {
    /// One entry per 10 ms of captured audio: the recorder frame it ends at, and
    /// its RMS in dBFS. 10 ms is fine enough to tell a key click (tens of ms)
    /// from a spoken word (a hundred ms and more of voicing).
    struct Level: Equatable { let endFrame: Int; let db: Float }

    /// A word cut by a preview's snapshot edge sits just before it, so coverage
    /// is checked from this far back.
    static let edgeMargin = 0.25
    /// Trailing silence that counts as "you paused" for the preview loop.
    static let pause = 0.3

    /// Loudness above which a buffer is speech, or nil when this recording does
    /// not separate speech from noise (too short, or under 12 dB of range).
    /// Floor = 5th percentile; threshold sits 6–15 dB above it, a quarter of the
    /// way to the loudest buffer. The 15 dB cap keeps one loud click from lifting
    /// it over a quietly spoken word.
    static func threshold(_ levels: [Level]) -> Float? {
        guard levels.count >= 80 else { return nil }   // under ~0.8s: can't judge
        let dbs = levels.map(\.db).sorted()
        let floor = dbs[dbs.count / 20]
        guard let top = dbs.last, top - floor >= 12 else { return nil }
        return floor + min(max(0.25 * (top - floor), 6), 15)
    }

    /// Speech has been heard, and the last `silence` seconds are below the speech
    /// threshold. The speech floor (`minSpeechWindows`) keeps one door slam or key
    /// click from counting as "the user spoke and stopped".
    static func endedBySilence(_ levels: [Level], frames: Int, rate: Double, silence: Double) -> Bool {
        guard let th = threshold(levels) else { return false }
        guard loudWindows(levels, from: 0, to: frames, threshold: th) >= minSpeechWindows else { return false }
        let from = frames - Int(silence * rate)
        guard from > 0 else { return false }
        return self.silent(levels, from: from, to: frames, threshold: th)
    }

    /// 10 ms windows of voicing before silence can end a listen: a spoken word is
    /// a hundred ms and more, a click is tens.
    static let minSpeechWindows = 10

    /// How many windows overlapping frames `from...to` are at or above `threshold`.
    static func loudWindows(_ levels: [Level], from: Int, to: Int, threshold: Float) -> Int {
        var start = 0, n = 0
        for l in levels {
            defer { start = l.endFrame }
            if l.endFrame <= from { continue }
            if start > max(to, from) { break }
            if l.db >= threshold { n += 1 }
        }
        return n
    }

    /// True when every window overlapping frames `from...to` is below `threshold`.
    static func silent(_ levels: [Level], from: Int, to: Int, threshold: Float) -> Bool {
        loudWindows(levels, from: from, to: to, threshold: threshold) == 0
    }

    /// RMS of each 10 ms window of a buffer's first channel, in dBFS. A format we
    /// can't read reports one full-scale (0 dB) window, i.e. speech: the safe answer.
    static func windowDBs(_ b: AVAudioPCMBuffer) -> [Float] {
        guard let ch = b.floatChannelData, b.frameLength > 0 else { return [0] }
        let n = Int(b.frameLength)
        let stride = b.format.isInterleaved ? Int(b.format.channelCount) : 1
        let win = max(Int(b.format.sampleRate / 100), 1)
        var out: [Float] = []
        out.reserveCapacity(n / win + 1)
        var i = 0
        while i < n {
            let end = min(i + win, n)
            var sum: Float = 0
            for j in i..<end { let s = ch[0][j * stride]; sum += s * s }
            out.append(10 * log10(max(sum / Float(end - i), 1e-12)))
            i = end
        }
        return out
    }
}

/// Each feed closure owns its own gate, so a late callback from an old session
/// cannot enter a new session. Closing waits for any admitted write to finish.
final class DictationCaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private var deadline: ContinuousClock.Instant?
    private var firstWriteAt: Date?

    /// When the first audio was admitted.
    var firstWrite: Date? { lock.lock(); defer { lock.unlock() }; return firstWriteAt }

    /// The callback enforces the deadline even if the main actor is busy when
    /// the stop task's sleep ends. ASR load must not extend capture indefinitely.
    func finish(until deadline: ContinuousClock.Instant) {
        lock.lock(); defer { lock.unlock() }
        self.deadline = deadline
    }

    @discardableResult
    func whileOpen(_ write: () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard open else { return false }
        if let deadline, ContinuousClock.now >= deadline { open = false; return false }
        if firstWriteAt == nil { firstWriteAt = Date() }
        write()
        return true
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        open = false
    }
}
