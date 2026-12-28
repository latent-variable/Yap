import AVFoundation

/// Low-latency streaming player. Accepts int16 mono PCM at 24 kHz, converts to
/// float buffers, and schedules them on an AVAudioPlayerNode as they arrive.
/// Speed, pitch and one request's effect are `VoiceChain`'s.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let chain = VoiceChain()
    private let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 24000, channels: 1, interleaved: false)!

    // A single serial queue owns EVERY player-node call (schedule/play/pause/
    // stop/reset) and all the mutable state below. Every entry point hops onto
    // it, so node calls never run concurrently (no data race) and buffer
    // completions dispatch back onto it asynchronously (no lock is held across a
    // node call, so a completion delivered during reset() can't deadlock). The
    // AVAudioEngine itself (start/isRunning) is engine-level, not node-level, and
    // stays on the calling thread.
    private let q = DispatchQueue(label: "com.yap.audioplayer")

    private var leftoverByte: UInt8?
    private var scheduledFrames: AVAudioFrameCount = 0
    // Cumulative frames the node reported as PLAYED BACK this session. Unlike
    // `scheduledFrames` (a level, which drains to 0 whether the audio was heard
    // or discarded) this only ever goes up, and only on a real completion — so a
    // probe can assert that audio actually rendered rather than that wall-clock
    // time passed. Test-only reader: `playedSeconds`.
    private var playedFrames: UInt64 = 0
    // What has arrived and may not be played yet, and when it may.
    private var cushion = SpeechCushion()
    // The node has been told to play. False before the start, and after running dry.
    private var primed = false
    // Since when there has been nothing left to play, with more to come.
    private var dryAt: Double?
    /// Told, on the player's queue, how many seconds each such gap lasted. Set it before
    /// the first `start`.
    var onGap: ((Double) -> Void)?
    // User paused. While set, incoming chunks still buffer but never (re)start
    // the node — otherwise the next streamed chunk silently un-pauses playback.
    private var paused = false
    // Stream finished (flush called): running out of audio is the end, not a gap.
    private var ended = false
    // Is a playback session live? The engine's render thread + its
    // AUScheduledParameterRefresher spin continuously while the engine runs, so we
    // STOP the engine when idle (see stop()) to stop burning CPU/energy between
    // reads. `active` guards the config-change recovery from restarting a parked
    // engine on a route change while nothing is playing.
    // Main-thread-confined, like the engine calls it guards: start()/stop()/
    // resume() are invoked from @MainActor AppState, and the config observer runs
    // on queue:.main. It is deliberately NOT `q`-owned (that queue owns node/buffer
    // state); there is no cross-thread access, so no lock is needed.
    private var active = false
    // Bumped on every start()/stop(). A scheduleBuffer completion from a previous
    // session carries the old epoch and is ignored, so it can't decrement (and
    // underflow, since the count is unsigned) the new session's frame counter.
    private var epoch: UInt64 = 0
    // What is heard: `heardFrame` frames into the read at uptime `heardAt`, moving on
    // at `heardRate` while `sounding`. Set again by every buffer that finishes, so a
    // gap in the stream, a pause or a new speed never adds up to an error. The
    // node's own clock would not do: it runs on through a gap.
    private var heardFrame = 0.0
    private var heardAt = 0.0
    private var heardRate = 1.0
    private var sounding = false
    // A buffer reports that it was played back this long after its end was heard.
    // Measured with a rising tone, at 1.0 and 1.5.
    private static let completionLag = 0.014

    private var configObserver: NSObjectProtocol?

    init() {
        engine.attach(player)
        chain.install(in: engine, from: player, format: inFormat)
        // A hardware/route change — e.g. the dictation mic engine starting or
        // stopping — stops this engine AND can tear down its connections. Without
        // recovery the voice goes permanently silent until relaunch. Rebuild the
        // graph and restart on every configuration change.
        // queue: .main so the graph rebuild/restart runs on a consistent thread
        // (the notification can fire on an arbitrary background thread).
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.recoverFromConfigChange() }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    private func recoverFromConfigChange() {
        chain.wire(in: engine, from: player, format: inFormat)
        // Only restart if we're actually mid-playback. Restarting a parked engine
        // on an idle route change would put its render thread right back to
        // spinning — the very drain we stop the engine to avoid.
        if active && !engine.isRunning { try? engine.start() }
    }

    // Two setters, because dragging the volume during a read that asked for its
    // own pitch must not put the user's pitch back.
    func setVolume(_ volume: Float) { player.volume = max(0, min(1, volume)) }
    func setPitch(cents: Float) { chain.time.pitch = cents }   // -2400...2400

    /// Playback speed via time-stretch (pitch preserved). Safe to change live,
    /// even mid-playback — takes effect on the audio currently streaming.
    func setRate(_ rate: Float) {
        let r = max(0.25, min(4.0, rate))
        chain.time.rate = r
        q.async {
            self.settle()
            self.heardRate = Double(r)
            self.cushion.rate = Double(r)
        }
    }

    // MARK: what is heard (on `q`)

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// How far into the read the listener is, in frames.
    private func heard() -> Double {
        let moved = sounding ? max(0, now - heardAt) * 24000 * heardRate : 0
        // Buffers are 0.2 s: one that should have finished long ago means the sound has
        // stalled, and the count waits for it.
        return min(heardFrame + moved, Double(playedFrames) + min(7200, Double(scheduledFrames)))
    }

    /// Hold the count where it is now; what follows moves on from here.
    private func settle() {
        heardFrame = heard()
        if now > heardAt { heardAt = now }
    }

    /// Sound begins again, after the time it takes to come out of the chain.
    private func sound() {
        settle()
        heardAt = now + latency
        sounding = true
    }

    /// From the node to the ear, in seconds.
    private var latency: Double { chain.time.auAudioUnit.latency + engine.outputNode.presentationLatency }

    /// Seconds of this read's audio (at 1.0) the listener has heard: it follows pauses,
    /// speed, the time stretch and gaps in the stream.
    var heardSeconds: Double { q.sync { heard() / 24000 } }

    /// Begin a fresh playback session. `cushionSeconds` of audio is buffered
    /// before playback starts (`SpeechCushion` asks for more when speech is being made slowly).
    /// `effect` lasts for this session: the next `start` without one takes it off.
    func start(volume: Float, pitchCents: Float, rate: Float, effect: VoiceEffect? = nil,
               cushionSeconds: Double = 0.35) throws {
        setVolume(volume)
        setPitch(cents: pitchCents)
        setRate(rate)
        q.sync {
            epoch &+= 1                  // invalidate any in-flight completions
            primed = false
            paused = false
            ended = false
            scheduledFrames = 0
            playedFrames = 0
            heardFrame = 0
            sounding = false
            leftoverByte = nil
            dryAt = nil
            cushion.start = max(0.05, cushionSeconds)
            cushion.begin(at: now)
            player.stop()
            player.reset()
        }
        if chain.choose(effect) {
            // The graph is only rewired while the engine is stopped.
            if engine.isRunning { engine.stop() }
            chain.wire(in: engine, from: player, format: inFormat)
        }
        chain.reset()
        active = true
        if !engine.isRunning {
            do { try engine.start() }
            catch {
                // Surface the failure instead of swallowing it: with the engine
                // dead, scheduled buffers never play, so scheduledFrames never
                // decrements and the caller's drain loop would spin forever. Let the
                // caller park + show an error instead.
                active = false
                throw error
            }
        }
        // engine running but the node waits for the cushion (see feed/flush)
    }

    /// Start playback now even if the cushion isn't full (call when the stream
    /// ends, so short clips below the cushion still play).
    func flush() {
        q.async {
            self.ended = true
            self.schedule(self.cushion.end())
            self.go()
        }
    }

    /// Feed raw int16 little-endian PCM bytes.
    func feed(_ data: Data) {
        q.async {
            var bytes = data
            if let lo = self.leftoverByte {
                // Prepend via a fresh buffer; Data.insert(at: 0) is O(N).
                bytes = Data([lo]) + data
                self.leftoverByte = nil
            }
            if bytes.count % 2 == 1 {
                self.leftoverByte = bytes.last
                bytes.removeLast()
            }
            guard !bytes.isEmpty else { return }
            let samples = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                // loadUnaligned, not bindMemory: Data's backing bytes aren't
                // guaranteed 2-byte aligned, and binding Int16 to misaligned
                // memory is UB / can crash.
                (0..<raw.count / 2).map { i in
                    Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768.0
                }
            }
            // The node is out of audio a moment before its end is heard, and reports it a
            // moment after. This piece must not slip in between and be played on its own.
            // Not `heard()`, which stands at 0 until the first sound is out: with a slow
            // headset that would look like running dry at the start of every read.
            let taken = self.heardFrame + (self.now - self.heardAt + self.latency + 0.03) * 24000 * self.heardRate
            if self.sounding, taken >= Double(self.playedFrames) + Double(self.scheduledFrames) { self.runDry() }
            let ready = self.cushion.feed(samples, at: self.now, queued: Double(self.scheduledFrames) / 24000)
            self.schedule(ready)
            if self.primed || !ready.isEmpty { self.go() }
        }
    }

    // MARK: the node (on `q`)

    /// Keep the node playing while it has something to play, unless the user paused.
    private func go() {
        guard !paused, scheduledFrames > 0, !(primed && player.isPlaying) else { return }
        primed = true
        player.play()
        sound()
        if let since = dryAt { onGap?(now - since) }
        dryAt = nil
    }

    private func schedule(_ samples: [Float]) {
        // In buffers of 0.2 s: `heard()` counts on them being this short.
        for from in stride(from: 0, to: samples.count, by: 4800) {
            schedule(samples[from..<min(samples.count, from + 4800)])
        }
    }

    private func schedule(_ samples: ArraySlice<Float>) {
        let frames = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        let dst = buffer.floatChannelData![0]
        for (i, x) in samples.enumerated() { dst[i] = x }
        let myEpoch = epoch
        scheduledFrames += frames
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.q.async {
                // ignore completions from a previous session; clamp so the
                // unsigned counter can never underflow
                guard myEpoch == self.epoch else { return }
                self.scheduledFrames = self.scheduledFrames >= frames ? self.scheduledFrames - frames : 0
                self.playedFrames &+= UInt64(frames)
                if self.sounding {
                    self.heardFrame = Double(self.playedFrames)
                    self.heardAt = self.now - Self.completionLag
                }
                if self.scheduledFrames == 0 { self.runDry() }
            }
        }
    }

    /// Everything was heard and more is to come: from here the cushion says when to go on.
    private func runDry() {
        guard primed, !paused, !ended else { return }
        heardFrame = Double(playedFrames) + Double(scheduledFrames)
        sounding = false
        primed = false
        dryAt = now
        cushion.ranDry()
    }

    func pause() {
        q.async {
            self.paused = true
            self.settle()
            self.sounding = false
            self.player.pause()
        }
    }

    /// Returns whether playback actually resumed — `false` if the engine couldn't
    /// restart, so the caller can avoid showing a "reading" state with no audio.
    @discardableResult
    func resume() -> Bool {
        active = true
        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            // Don't unpause the node behind a dead engine — leave it consistent.
            active = false
            NSLog("audio engine resume failed: \(error)")
            return false
        }
        q.async {
            self.paused = false
            // The user's own pause is no gap.
            if self.dryAt != nil { self.dryAt = self.now }
            // Its last buffer may have been reported while it was paused.
            if self.scheduledFrames == 0 { self.runDry() }
            // Nothing scheduled: the cushion is still filling, and feed() starts it.
            self.go()
        }
        return true
    }

    func stop() {
        q.sync {
            epoch &+= 1
            primed = false
            paused = false
            ended = false
            scheduledFrames = 0
            leftoverByte = nil
            dryAt = nil
            cushion.begin(at: now)   // drops what it still held
            player.stop()
            player.reset()
        }
        // Park the engine so its render thread stops spinning while idle. start()/
        // resume() restart it for the next read (the cushion hides the ~ms restart
        // latency). Engine calls stay off `q`, on the calling thread, per the graph
        // ownership contract above.
        active = false
        if engine.isRunning { engine.stop() }
    }

    /// Approximate: is anything still queued?
    var hasQueued: Bool { q.sync { scheduledFrames > 0 || cushion.heldSamples > 0 } }

    /// Seconds of audio scheduled but not yet played back.
    ///
    /// Drives stream backpressure. Both backends generate far faster than
    /// realtime (measured on a README-sized read: Kokoro 9.1x, Pocket 14.4x), and
    /// nothing in the read path used to wait for playback — so a long document
    /// queued *the whole thing* onto the node ahead of the listener: ~2,950
    /// buffers / 57 MB for 11 minutes of audio, and ~19,850 buffers / 381 MB for
    /// a 46k-character document. `AppState.stream` stalls the reader while this
    /// is over `maxQueuedSeconds`, which bounds the node to ~50 buffers / ~1 MB
    /// no matter how long the text is.
    var queuedSeconds: Double { q.sync { Double(Int(scheduledFrames) + cushion.heldSamples) / 24000.0 } }

    /// How far ahead of the listener we let the stream run. Far above the 0.35s
    /// prime cushion, so a stalled reader can never starve playback: at the
    /// slowest measured generation rate the backend refills this in a fraction of
    /// the time it takes to play.
    static let maxQueuedSeconds: Double = 10.0

    /// The backpressure policy, shared by the app (`AppState.streamGate`) and the
    /// `--backpressure` probe so both exercise the same loop rather than a copy.
    ///
    /// `sample` reports whether the read is still current and how much audio is
    /// queued; the returned closure is what `BackendClient.streamPCM` awaits after
    /// each chunk. Polling beats a continuation: the two conditions it waits on —
    /// playback draining and the read being superseded — share no signal to
    /// resume from, and at 10 Hz against a 10s budget the latency is irrelevant.
    static func gate(sample: @escaping @Sendable () async -> (live: Bool, queued: Double))
        -> @Sendable () async -> Bool {
        {
            while true {
                let s = await sample()
                if !s.live { return false }
                if s.queued <= maxQueuedSeconds { return true }
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return false }
            }
        }
    }

    /// Test hook (`--tailtest`): seconds of audio the node reported as played back
    /// this session. Cumulative, so it survives the queue draining to empty.
    var playedSeconds: Double { q.sync { Double(playedFrames) / 24000.0 } }

    /// Test hooks (`--apitest`, `--selftest`): what is currently applied.
    var currentRate: Float { chain.time.rate }
    var currentPitchCents: Float { chain.time.pitch }
    var currentEffect: VoiceEffect? { chain.effect }

    /// Test hook (`--wordtest`): plays to nobody and hands over what would be heard, with
    /// the uptime it would be heard at.
    func overhear(_ take: @escaping ([Float], Double) -> Void) {
        engine.mainMixerNode.outputVolume = 0
        let delay = engine.outputNode.presentationLatency
        chain.time.installTap(onBus: 0, bufferSize: 2400, format: inFormat) { b, when in
            take(Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))),
                 AVAudioTime.seconds(forHostTime: when.hostTime) + delay)
        }
    }

    /// Test hook (`--selftest`): observe engine run state to verify idle-parking.
    var isEngineRunning: Bool { engine.isRunning }
}
