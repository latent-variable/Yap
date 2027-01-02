import AVFoundation

/// Speech that is made and sent back to the program that asked for it (`POST
/// /synthesize`), a sentence at a time: compressed sound, and when each word of it
/// begins. Nothing is played, and nothing of it is kept.
enum SpeechSound {
    struct Word: Equatable {
        var place: WordPlace
        /// Seconds into the sentence's sound, as a decoder gives it.
        var at: Double
    }

    /// Where the voice comes from: `BackendClient.streamPCM`, or a made-up one in a test.
    /// It tells what each stretch is, hands over its PCM, and asks after each whole
    /// stretch whether to go on.
    typealias Voice = @Sendable (_ onMark: @escaping (SegmentMark) -> Void, _ onChunk: @escaping (Data) -> Void,
                                 _ goOn: @escaping @Sendable () async -> Bool) async throws -> Void

    enum Failure: LocalizedError {
        case noSentences, encoder(String)
        var errorDescription: String? {
            switch self {
            case .noSentences: return "the voice engine sent no sentences"
            case .encoder(let why): return "the sound could not be compressed: \(why)"
            }
        }
    }

    // MARK: the answer

    /// One line after another, whoever sends it, and nothing after the last one.
    private actor Lines {
        private let write: @Sendable (Data) async -> Bool
        private var before: Task<Bool, Never>?
        private var closed = false
        init(_ write: @escaping @Sendable (Data) async -> Bool) { self.write = write }

        /// False: nobody is there any more, or the last line is out.
        func send(_ line: Data, last: Bool = false) async -> Bool {
            guard !closed else { return false }
            closed = last
            let mine = Task { [before, write] in
                _ = await before?.value
                return await write(line + Data("\n".utf8))
            }
            before = mine
            return await mine.value
        }
    }

    /// One JSON object per line, for as long as it takes: each sentence's sound, its words
    /// as soon as they are known, and how it ended. Returns why it was stopped, or nil.
    @MainActor
    static func answer(sent: String, cleaned: String, semitones: Double, voice: @escaping Voice,
                       ear: @escaping @Sendable ([Float], [String]) async -> [Double?]? = WordEar.starts,
                       made: SpeechAhead.Counter = .init(),
                       refusal: @MainActor () -> String?, started: (Task<Void, Error>) -> Void = { _ in },
                       replaced: @MainActor (Task<Void, Error>) -> Bool = { _ in false },
                       write: @escaping @Sendable (Data) async -> Bool) async -> String? {
        let lines = Lines(write)
        if let why = refusal() {
            _ = await lines.send(AgentAPI.encode(["outcome": "stopped", "reason": why]), last: true)
            return why
        }
        var stopped: String?, failed: String?
        do {
            stopped = try await SpeechAhead.run(refusal: refusal, make: {
                try await make(sent: sent, cleaned: cleaned, semitones: semitones, voice: voice, ear: ear, sound: { n, sound in
                    made.add(sound.seconds)
                    return await lines.send(AgentAPI.encode(["sentence": n, "aac": sound.data.base64EncodedString(),
                                                             "seconds": AgentAPI.decimal(sound.seconds, places: 3)]))
                }, words: { n, words in
                    _ = await lines.send(AgentAPI.encode(["sentence": n, "words": words.map { w in
                        var o: [String: Any] = ["from": w.place.from, "to": w.place.to, "at": AgentAPI.decimal(w.at, places: 3)]
                        if w.place.rough { o["rough"] = true }
                        return o
                    }]))
                })
            }, started: started, replaced: replaced)
        } catch { failed = error.localizedDescription }
        var end = ["outcome": failed != nil ? "error" : stopped != nil ? "stopped" : "finished"]
        end["reason"] = stopped
        end["error"] = failed
        _ = await lines.send(AgentAPI.encode(end), last: true)
        return stopped
    }

    /// Takes the voice's stream apart into sentences. A sentence's sound is given as soon
    /// as it is there, and never waits for words: hearing them back takes a model that can
    /// need many seconds to load. `sound` says whether somebody is still there.
    static func make(sent: String, cleaned: String, semitones: Double, voice: Voice,
                     ear: @escaping @Sendable ([Float], [String]) async -> [Double?]?,
                     sound: @escaping @Sendable (Int, Sound) async -> Bool,
                     words: @escaping @Sendable (Int, [Word]) async -> Void) async throws {
        /// The stretch that is coming in. The stream hands over its parts one after another.
        final class Stretch: @unchecked Sendable {
            var mark: SegmentMark?, pcm = Data(), given = 0, failure: Error?, finding: [Task<Void, Never>] = []
        }
        let now = Stretch(), tracker = ReadTracker(sent: sent, cleaned: cleaned, ear: ear)
        try await voice({ now.mark = $0; now.pcm.removeAll(); tracker.mark($0) },
                        { now.pcm.append($0); tracker.audio($0) }, {
            guard let mark = now.mark, !Task.isCancelled else { return !Task.isCancelled }
            now.mark = nil
            do {
                var samples = floats(now.pcm)
                if semitones != 0 { samples = try OfflineSpeed.render(samples, sampleRate: rate, speed: 1, cents: Float(semitones * 100)) }
                let made = try compress(samples, quiet: mark.silence), n = now.given
                now.given += 1
                guard await sound(n, made) else { return false }
                let found = tracker.settled()
                now.finding.append(Task { await words(n, found.value.map { Word(place: $0.place, at: $0.at + made.delay) }) })
                return !Task.isCancelled
            } catch {
                now.failure = error
                return false
            }
        })
        if let failure = now.failure { throw failure }
        guard !Task.isCancelled else { return }
        if now.given == 0 { throw Failure.noSentences }
        for task in now.finding { await task.value }
    }

    // MARK: the sound

    static let rate = 24000.0
    private static let bitsPerSecond = 32000
    private static let packet = 1024    // samples in one AAC packet

    struct Sound {
        var data: Data
        /// How long it is when it is decoded.
        var seconds: Double
        /// The encoder's own start, in seconds: the first sample comes this much later.
        var delay: Double
    }

    /// AAC-LC in ADTS, which needs no header of its own: each piece can be decoded alone,
    /// and pieces can be put one after another. The last `quiet` samples are the pause
    /// after the sentence. The encoder's start is taken off it, so the pause between two
    /// pieces is as long as it is in a read.
    static func compress(_ samples: [Float], quiet: Int) throws -> Sound {
        guard let from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let to = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1]),
              let converter = AVAudioConverter(from: from, to: to) else { throw Failure.encoder("no AAC encoder") }
        converter.bitRate = bitsPerSecond
        let delay = Int(converter.primeInfo.leadingFrames)
        let speech = max(0, samples.count - quiet)
        let wanted = max((delay + speech + packet - 1) / packet, (samples.count + packet / 2) / packet)

        // Enough quiet behind it that the encoder fills every packet that is wanted.
        let length = wanted * packet + packet
        guard let input = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(length)),
              let into = input.floatChannelData?[0] else { throw Failure.encoder("no memory") }
        into.update(repeating: 0, count: length)
        samples.withUnsafeBufferPointer { if let base = $0.baseAddress { into.update(from: base, count: min(samples.count, length)) } }
        input.frameLength = AVAudioFrameCount(length)

        let output = AVAudioCompressedBuffer(format: to, packetCapacity: 64, maximumPacketSize: converter.maximumOutputPacketSize)
        var data = Data(), count = 0, fed = false
        while count < wanted {
            var problem: NSError?
            let status = converter.convert(to: output, error: &problem) { _, state in
                if fed { state.pointee = .endOfStream; return nil }
                fed = true
                state.pointee = .haveData
                return input
            }
            guard status != .error, output.packetCount > 0, let packets = output.packetDescriptions else {
                throw Failure.encoder(problem?.localizedDescription ?? "it stopped early")
            }
            for p in UnsafeBufferPointer(start: packets, count: Int(output.packetCount)).prefix(wanted - count) {
                data.append(contentsOf: header(size: Int(p.mDataByteSize)))
                data.append(output.data.advanced(by: Int(p.mStartOffset)).assumingMemoryBound(to: UInt8.self), count: Int(p.mDataByteSize))
                count += 1
            }
        }
        return Sound(data: data, seconds: Double(count * packet) / rate, delay: Double(delay) / rate)
    }

    /// The seven bytes of ADTS before every packet: AAC-LC, 24 kHz, one channel, no checksum.
    private static func header(size: Int) -> [UInt8] {
        let all = size + 7, rateIndex: UInt8 = 6, channels: UInt8 = 1
        return [0xFF, 0xF1, 1 << 6 | rateIndex << 2, channels << 6 | UInt8(all >> 11 & 3),
                UInt8(all >> 3 & 0xFF), UInt8(all & 7) << 5 | 0x1F, 0xFC]
    }

    private static func floats(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
        }
    }
}
