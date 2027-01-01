import Foundation

struct VoiceInfo: Identifiable, Decodable, Hashable {
    let id: String
    let lang: String
    let lang_label: String
    let gender: String
    /// Server-supplied grouping label (Pocket: "Pocket Voices" / "✨ Cloned").
    /// Absent for Kokoro voices (grouped by language instead).
    var section: String? = nil
    /// Pocket cloned refs need the cloning weights loaded to be usable.
    var needs_cloning: Bool? = nil
}

struct HealthInfo: Decodable, Equatable {
    let status: String
    let model_loaded: Bool
    let files_present: Bool
    let models_dir: String
    let error: String?
    let sample_rate: Int
    let provider_mode: String?
    let active_providers: [String]?
    let available_providers: [String]?
}

/// Thin HTTP client for the local Kokoro backend.
struct BackendClient {
    var base = URL(string: "http://127.0.0.1:8766")!
    // One reused session — a computed property would spin up (and leak) a fresh
    // URLSession, with its own connection pool + delegate thread, on every call.
    private let session: URLSession

    /// `session`: a test gives its own.
    init(session: URLSession? = nil) {
        if let session { self.session = session; return }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 600
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    /// Build a request already carrying the shared-secret Bearer token. Every
    /// call to the backend goes through this — the sidecar rejects anything
    /// without the token (so a website's cross-origin POST can't drive it).
    private func authed(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        if let t = BackendAuth.token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        return req
    }

    func health() async -> HealthInfo? {
        var req = authed(base.appending(path: "health"))
        req.timeoutInterval = 2
        guard let (data, _) = try? await session.data(for: req) else { return nil }
        return try? JSONDecoder().decode(HealthInfo.self, from: data)
    }

    /// Prove a backend we did NOT spawn is genuinely ours before trusting it
    /// with captured text: send a random nonce to /verify and confirm it
    /// returns HMAC(token, nonce). An impostor that can't read the 0600 token
    /// file can't produce a matching proof. /verify is auth-exempt, so this
    /// probe never leaks the token to an unverified listener.
    func verifyAuthentic() async -> Bool {
        let nonce = Data((0..<24).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        // No local token → can't verify. Fail closed: don't trust a backend we
        // can't authenticate.
        guard let expected = BackendAuth.proof(nonce: nonce) else { return false }
        var url = base.appending(path: "verify")
        url.append(queryItems: [URLQueryItem(name: "nonce", value: nonce)])
        // Deliberately UNauthenticated: we're probing a backend we haven't
        // trusted yet, so we must not hand it the token. /verify is auth-exempt
        // and reveals only an HMAC over our nonce, never the token itself.
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        struct Resp: Decodable { let proof: String }
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let r = try? JSONDecoder().decode(Resp.self, from: data) else { return false }
        // Constant-time compare: don't short-circuit on the first mismatching
        // hex digit, so the proof check can't leak per-byte timing (server side
        // already uses hmac.compare_digest).
        let a = Array(r.proof.utf8), b = Array(expected.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    func voices(engine: String = "kokoro") async -> [VoiceInfo] {
        struct Resp: Decodable { let voices: [VoiceInfo] }
        var url = base.appending(path: "voices")
        url.append(queryItems: [URLQueryItem(name: "engine", value: engine)])
        guard let (data, _) = try? await session.data(for: authed(url)),
              let r = try? JSONDecoder().decode(Resp.self, from: data) else { return [] }
        return r.voices
    }

    /// Pocket engine status. `cloning` = the cloning weights are loaded;
    /// `cloning_installed` = the cloning weights are on disk (which is a
    /// different question from `cloning`, i.e. whether they are LOADED yet).
    struct EngineInfo: Decodable, Equatable {
        let installed: Bool; let loaded: Bool
        var cloning: Bool? = nil
        var cloning_installed: Bool? = nil
    }
    func engines() async -> (kokoro: EngineInfo?, pocket: EngineInfo?) {
        struct Resp: Decodable { let kokoro: EngineInfo; let pocket: EngineInfo }
        let req = authed(base.appending(path: "engines"))
        guard let (data, _) = try? await session.data(for: req),
              let r = try? JSONDecoder().decode(Resp.self, from: data) else { return (nil, nil) }
        return (r.kokoro, r.pocket)
    }

    /// Stream the Pocket-deps install, line by line, for a progress view.
    func installPocket(onLine: @escaping (String) -> Void) async throws {
        var req = authed(base.appending(path: "engines/pocket/install"))
        req.httpMethod = "POST"
        req.timeoutInterval = 1800
        let (bytes, _) = try await session.bytes(for: req)
        for try await line in bytes.lines { onLine(line) }
    }

    /// Stream the cloning-weights fetch. Never throws: cloning is an add-on, and a
    /// failed fetch must leave the catalog voices working rather than surface as an
    /// engine error. The caller checks `cloning_installed` for the verdict.
    func installCloningWeights(onLine: @escaping (String) -> Void) async {
        var req = authed(base.appending(path: "engines/pocket/cloning/install"))
        req.httpMethod = "POST"
        req.timeoutInterval = 1800
        do {
            let (bytes, _) = try await session.bytes(for: req)
            for try await line in bytes.lines { onLine(line) }
        } catch {
            onLine("could not fetch the cloning weights: \(error.localizedDescription)")
        }
    }

    /// Pre-load the Pocket model + a voice so the first read isn't a cold wait.
    /// Returns whether the model is loaded afterward — `false` on failure, so the
    /// caller must not loop re-warming (a failed warm that re-triggered itself
    /// would spin the backend).
    func warmPocket(voice: String) async -> Bool {
        var url = base.appending(path: "engines/pocket/warm")
        url.append(queryItems: [URLQueryItem(name: "voice", value: voice)])
        var req = authed(url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        struct R: Decodable { let loaded: Bool? }
        guard let (data, _) = try? await session.data(for: req),
              let r = try? JSONDecoder().decode(R.self, from: data) else { return false }
        return r.loaded ?? false
    }

    /// Offload an engine's model to reclaim memory (only the active engine need
    /// stay resident). No-op if already unloaded; the next read lazily reloads.
    func unloadEngine(_ name: String) async {
        var req = authed(base.appending(path: "engines/\(name)/unload"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        _ = try? await session.data(for: req)
    }

    /// Download the curated starter reference voices.
    func fetchStarterVoices(onLine: @escaping (String) -> Void) async throws {
        var req = authed(base.appending(path: "voices/hd/starters"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        let (bytes, _) = try await session.bytes(for: req)
        for try await line in bytes.lines { onLine(line) }
    }

    private func synthRequest(_ text: String, voice: String, speed: Double,
                              pauseScale: Double, engine: String, wav: Bool, marks: Bool = false,
                              pitch: Double = 0, quickStart: Bool = false) -> URLRequest {
        var url = base.appending(path: "synthesize")
        if wav { url.append(queryItems: [URLQueryItem(name: "format", value: "wav")]) }
        var req = authed(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["text": text, "voice": voice, "speed": speed,
                                   "pause_scale": pauseScale, "engine": engine]
        if marks { body["marks"] = true }
        if pitch != 0 { body["pitch"] = pitch }
        if quickStart { body["quick_start"] = true }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// Stream raw int16 PCM. `onChunk` receives bytes as they arrive.
    ///
    /// `awaitCapacity` is the flow-control hook, called after every chunk is
    /// handed over. It may suspend (while the consumer is saturated) and returns
    /// `false` to abandon the stream. Suspending here stops draining the socket,
    /// so the kernel receive window closes and the backend blocks on write — real
    /// backpressure, applied all the way back to the synthesizer rather than
    /// letting it run a whole document ahead of the listener.
    ///
    /// `pitch` is what the player will shift by, in semitones: the sidecar only
    /// gives back the level the shift costs.
    ///
    /// `onMark`, when given, is told what each stretch of audio is just before its
    /// first chunk. An older sidecar sends no marks and it is never called.
    func streamPCM(text: String, voice: String, speed: Double, pauseScale: Double = 1.0,
                   engine: String = "kokoro",
                   pitch: Double = 0,
                   quickStart: Bool = false,
                   awaitCapacity: (@Sendable () async -> Bool)? = nil,
                   onMark: ((SegmentMark) -> Void)? = nil,
                   onChunk: @escaping (Data) -> Void) async throws {
        let req = synthRequest(text, voice: voice, speed: speed, pauseScale: pauseScale,
                               engine: engine, wav: false, marks: onMark != nil, pitch: pitch,
                               quickStart: quickStart)
        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "Yap", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "backend HTTP \(http.statusCode)"])
        }
        // Bytes the backend appends to a stream it finished. A synthesis failure
        // partway through can't change the status code (the 200 is long gone) and
        // can't abort the body either — uvicorn still terminates the chunked
        // response cleanly, so a truncated read looked exactly like a finished
        // one and the app announced it as success. The footer is what tells the
        // two apart; it is stripped here and never reaches the player.
        //
        // Absent header = an older sidecar that doesn't send one (BackendManager
        // reuses a backend it finds running), so the check is skipped rather than
        // failing every read.
        let footer: [UInt8]? = (response as? HTTPURLResponse)
            .flatMap { $0.value(forHTTPHeaderField: "X-Stream-Footer") }
            .flatMap { $0.isEmpty ? nil : Array($0.utf8) }
        let hold = footer?.count ?? 0
        // Collect into a contiguous [UInt8] (amortized O(1) append, no Data
        // copy-on-write churn) and flush ~0.2s chunks. AsyncBytes already
        // buffers at the transport layer, so this doesn't suspend per byte.
        var buf = [UInt8]()
        buf.reserveCapacity(16384)
        let marked = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Marks") == "1"
        var left = 0   // audio bytes of the marked stretch still to come
        for try await b in bytes {
            buf.append(b)
            if marked {
                if left == 0 {
                    // Between stretches: a mark, or the footer, which is left in `buf`.
                    guard buf[0] == UInt8(ascii: "M"), buf.count >= 5 else { continue }
                    let size = (1...4).reduce(0) { $0 | Int(buf[$1]) << (8 * ($1 - 1)) }
                    guard buf.count == 5 + size else { continue }
                    let mark = try JSONDecoder().decode(SegmentMark.self, from: Data(buf[5...]))
                    left = (mark.samples + mark.silence) * 2
                    onMark?(mark)
                    buf.removeAll(keepingCapacity: true)
                } else if buf.count == min(9600, left) {
                    left -= buf.count
                    onChunk(Data(buf))
                    buf.removeAll(keepingCapacity: true)
                    // Only between stretches: placing the words of one needs all of it.
                    if left == 0, let awaitCapacity, await awaitCapacity() == false { return }
                }
                continue
            }
            if buf.count >= 9600 + hold { // ~0.2s of audio, plus the held-back tail
                // Keep the last `hold` bytes: any of them could turn out to be
                // the footer, and the footer must never be played.
                let n = buf.count - hold
                onChunk(Data(buf[0..<n]))
                buf.removeFirst(n)
                // Returning here abandons the sequence, which deinits the
                // AsyncBytes iterator and cancels the underlying URLSession task
                // — the backend sees the disconnect and stops synthesizing the
                // rest. Before this, a superseded read was only *ignored*: its
                // bytes were dropped on the floor while the backend kept
                // generating the whole document and contending for the engine
                // lock with the read that replaced it. Deliberate teardown, so it
                // skips the footer check below.
                if let awaitCapacity, await awaitCapacity() == false { return }
            }
        }
        if marked || footer != nil {
            // A marked stream says how long each stretch is, so it must end between two of
            // them with the footer and nothing else. Every sidecar that marks sends one.
            let whole = marked ? left == 0 && buf == footer : buf.suffix(hold).elementsEqual(footer ?? [])
            guard whole, let footer else {
                throw NSError(domain: "Yap", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Synthesis stopped partway — the read is incomplete"])
            }
            buf.removeLast(footer.count)
        }
        if !buf.isEmpty { onChunk(Data(buf)) }
    }

    /// Have the sidecar make this text's speech and hold it for a read that may come.
    /// `onSentence` is told the length of each sentence as it is ready. Cancelling ends it
    /// after the sentence it is at.
    func prepare(text: String, voice: String, engine: String, pitch: Double,
                 onSentence: @escaping (Double) -> Void) async throws {
        var req = synthRequest(text, voice: voice, speed: 1, pauseScale: 1, engine: engine, wav: false, pitch: pitch)
        req.url = base.appending(path: "prepare")
        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "Yap", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "backend HTTP \(http.statusCode)"])
        }
        for try await line in bytes.lines {
            guard let seconds = Double(line) else {
                throw NSError(domain: "Yap", code: 500, userInfo: [NSLocalizedDescriptionKey: "the engine failed"])
            }
            onSentence(seconds)
        }
    }

    /// Fetch a complete WAV (for export).
    func wav(text: String, voice: String, speed: Double, pauseScale: Double = 1.0,
             engine: String = "kokoro", pitch: Double = 0) async throws -> Data {
        let req = synthRequest(text, voice: voice, speed: speed, pauseScale: pauseScale,
                               engine: engine, wav: true, pitch: pitch)
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "Yap", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "backend HTTP \(http.statusCode)"])
        }
        return data
    }
}
