import AVFoundation
import Foundation
import FluidAudio

/// Headless dictation probes. Need the English models already downloaded (any
/// prior dictation does it).
///
/// `Yap --dictbench <audio> [v2|v3]` times one batch pass (the call stop makes)
/// at several utterance lengths: "how long does a final pass cost" as a number.
///
/// `Yap --dictstop <audio> [seconds] [--legacy]` runs the real `Dictation`
/// session (queues, pump, preview loop, stop path) fed from the file in real
/// time instead of the mic, then a pause of room noise, then stop. Reports how
/// long stop took, which path it took, and whether the text matches a fresh
/// full pass over the same audio. `--legacy` forces the full final pass, the
/// pre-reuse behaviour, as the control. `--quick` tests immediate/paused stop only.
enum DictationProbe {
    /// Decode a speech file to the shape the mic tap hands us: 48 kHz mono Float32.
    static func loadMicLike(_ path: String) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let src = file.processingFormat
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw NSError(domain: "dictbench", code: 1)
        }
        try file.read(into: inBuf)
        let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let conv = AVAudioConverter(from: src, to: dst)!
        let cap = AVAudioFrameCount(Double(inBuf.frameLength) * 48_000 / src.sampleRate) + 4096
        let out = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: cap)!
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true; status.pointee = .haveData; return inBuf
        }
        if let err { throw err }
        return out
    }

    static func prefix(_ b: AVAudioPCMBuffer, seconds: Double) -> AVAudioPCMBuffer {
        let n = min(AVAudioFrameCount(seconds * b.format.sampleRate), b.frameLength)
        let out = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: n)!
        out.frameLength = n
        memcpy(out.floatChannelData![0], b.floatChannelData![0], Int(n) * MemoryLayout<Float>.size)
        return out
    }

    /// Room noise at about -60 dBFS, so the probe's silence looks like a mic's
    /// and not like digital zeros. Deterministic (LCG) so runs are comparable.
    static func addNoise(_ b: AVAudioPCMBuffer, seed: UInt32 = 1) {
        var x = seed
        let p = b.floatChannelData![0]
        for i in 0..<Int(b.frameLength) {
            x = x &* 1_664_525 &+ 1_013_904_223
            p[i] += (Float(x >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
    }

    static func silence(seconds: Double, format: AVAudioFormat) -> AVAudioPCMBuffer {
        let n = AVAudioFrameCount(seconds * format.sampleRate)
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(n, 1))!
        b.frameLength = n
        memset(b.floatChannelData![0], 0, Int(n) * MemoryLayout<Float>.size)
        return b
    }

    static func join(_ a: AVAudioPCMBuffer, _ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        let out = AVAudioPCMBuffer(pcmFormat: a.format, frameCapacity: a.frameLength + b.frameLength)!
        out.frameLength = a.frameLength + b.frameLength
        let fs = MemoryLayout<Float>.size
        memcpy(out.floatChannelData![0], a.floatChannelData![0], Int(a.frameLength) * fs)
        memcpy(out.floatChannelData![0] + Int(a.frameLength), b.floatChannelData![0], Int(b.frameLength) * fs)
        return out
    }

    static func words(_ s: String) -> [Substring] {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
    }

    static func runStop(path: String, seconds: Double, legacy: Bool, quick: Bool) -> Never {
        Task { @MainActor in
            do {
                Dictation.forceFinalPass = legacy
                let speech = try loadMicLike(path)
                let d = Dictation()
                await d.loadModelAwaiting(.english)
                await d.awaitFinalModel()
                let ref = try await BatchEar.load(Dictation.EngineChoice.english.finalModel)
                print(String(format: "%@ — %.0fs of speech, then a pause, then stop", legacy ? "LEGACY (always final pass)" : "NEW",
                             min(seconds, Double(speech.frameLength) / speech.format.sampleRate)))
                var failures = 0
                for gap in (quick ? [0.0, 2.0] : [0.0, 0.3, 0.6, 1.0, 2.0]) {
                    let audio = join(prefix(speech, seconds: seconds), silence(seconds: gap, format: speech.format))
                    if gap == 0 {
                        // A quiet last word can fall below the old loudness threshold.
                        let first = max(0, Int(audio.frameLength) - Int(audio.format.sampleRate * 0.5))
                        for i in first..<Int(audio.frameLength) { audio.floatChannelData![0][i] *= 0.12 }
                    }
                    addNoise(audio)
                    let feed = try await d.startSimulated(format: audio.format)
                    var off: AVAudioFrameCount = 0
                    let t = Date()
                    while off < audio.frameLength {
                        let n = min(4096, audio.frameLength - off)
                        let chunk = AVAudioPCMBuffer(pcmFormat: audio.format, frameCapacity: n)!
                        chunk.frameLength = n
                        memcpy(chunk.floatChannelData![0], audio.floatChannelData![0] + Int(off), Int(n) * 4)
                        feed(chunk)
                        off += n
                        // Real time: the mic hands over a buffer when it's full.
                        let due = t.addingTimeInterval(Double(off) / audio.format.sampleRate)
                        let wait = due.timeIntervalSinceNow
                        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                    }
                    let s0 = Date()
                    let text = await d.stopAndTranscribe() ?? ""
                    let stopMs = Date().timeIntervalSince(s0) * 1000
                    let raw = try await ref.transcribe(audio)
                        .text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let full = Prefs.shared.removeFillers ? Fillers.clean(raw) : raw   // as stop does
                    // Words are the contract. The batch model's punctuation shifts
                    // with how much trailing silence it hears (the full pass itself
                    // gains/drops a final period between a 1s and a 2s pause), so a
                    // punctuation-only difference is reported, not failed.
                    let sameWords = words(text) == words(full)
                    let finalDecoded = d.lastStop.hasPrefix("final pass") || d.lastStop.hasPrefix("final segment")
                    if !finalDecoded { failures += 1; print("FAILED: ending was not decoded") }
                    if !sameWords { failures += 1 }
                    let verdict = text == full ? "identical" : sameWords ? "same words (punctuation differs)" : "WORDS DIFFER"
                    let ph = d.lastStopPhases
                    print(String(format: "  pause %.1fs: stop %5.0f ms  %-16@ %@  [window %.0f, pump %.0f, preview wait %.0f, decode %.0f]",
                                 gap, stopMs, d.lastStop.components(separatedBy: " in ").first ?? "", verdict,
                                 ph.window, ph.pump, ph.previewWait, ph.decode))
                    if !sameWords { print("     pasted: …\(text.suffix(90))\n     full:   …\(full.suffix(90))") }
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
                // #95: do two FULL passes of the same speech already disagree when
                // only the trailing silence differs? If so, a word difference at a
                // given pause is the batch model, not the stop path.
                func fullPass(_ pad: Double) async throws -> String {
                    let a = join(prefix(speech, seconds: seconds), silence(seconds: pad, format: speech.format))
                    return try await ref.transcribe(a).text
                }
                let one = try await fullPass(1), two = try await fullPass(2)
                print("  full pass, 1s vs 2s trailing silence: \(words(one) == words(two) ? "same words" : "WORDS DIFFER")")
                if words(one) != words(two) { print("     1s: …\(one.suffix(90))\n     2s: …\(two.suffix(90))") }
                print(failures == 0 ? "ALL WORDS MATCH" : "\(failures) REGRESSION(S)")
                exit(failures == 0 ? 0 : 1)
            } catch {
                print("dictstop FAILED: \(error)"); exit(1)
            }
        }
        dispatchMain()
    }

    /// Press stop at the final word's onset, while real-time tap buffers keep
    /// arriving. The immediate-stop control must lose the post-press audio.
    /// `--dictlive <audio> [english|multilingual]`: a session in real time, then the live
    /// words beside the inserted text. They come from two models, so a live model that
    /// does not know the language shows up as words the other never heard.
    static func runLive(path: String, choice: Dictation.EngineChoice) -> Never {
        Task { @MainActor in
            do {
                let d = Dictation()
                await d.loadModelAwaiting(choice)
                await d.awaitFinalModel()
                let audio = try loadMicLike(path)
                addNoise(audio)
                let feed = try await d.startSimulated(format: audio.format)
                let t = Date()
                var off: AVAudioFrameCount = 0
                while off < audio.frameLength {
                    let n = min(4096, audio.frameLength - off)
                    let chunk = AVAudioPCMBuffer(pcmFormat: audio.format, frameCapacity: n)!
                    chunk.frameLength = n
                    memcpy(chunk.floatChannelData![0], audio.floatChannelData![0] + Int(off), Int(n) * 4)
                    feed(chunk)
                    off += n
                    let wait = t.addingTimeInterval(Double(off) / audio.format.sampleRate).timeIntervalSinceNow
                    if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                }
                let live = d.partial
                let text = await d.stopAndTranscribe() ?? ""
                let heard = Set(words(text)), shared = words(live).filter(heard.contains).count
                print("live (\(choice.liveModelName)): \(live)\ninserted (\(d.typingModel.name)): \(text)")
                let ok = !heard.isEmpty && Double(shared) >= 0.6 * Double(words(text).count)
                print("\(ok ? "PASS" : "FAILED"): \(shared) live words are among the \(words(text).count) inserted")
                exit(ok ? 0 : 1)
            } catch { print("FAILED: \(error)"); exit(1) }
        }
        dispatchMain()
    }

    static func runEnding(path: String, immediate: Bool) -> Never {
        Task { @MainActor in
            do {
                Dictation.immediateStop = immediate
                let audio = try loadMicLike(path)
                addNoise(audio)
                let d = Dictation()
                await d.loadModelAwaiting(.english)
                await d.awaitFinalModel()
                let ref = try await BatchEar.load(Dictation.EngineChoice.english.finalModel)
                let full = try await ref.transcribe(audio)
                guard let lastWord = full.tokenTimings?.last(where: {
                    $0.token.first?.isWhitespace == true && $0.token.contains(where: { $0.isLetter })
                }) else { throw NSError(domain: "dictending", code: 1) }
                let stopFrame = max(1, min(Int(audio.frameLength) - 1,
                                          Int(lastWord.startTime * audio.format.sampleRate)))
                let feed = try await d.startSimulated(format: audio.format)
                var off = 0
                let began = Date()
                func feedThrough(_ limit: Int) async throws {
                    while off < limit {
                        let n = min(4096, limit - off)
                        let chunk = AVAudioPCMBuffer(pcmFormat: audio.format, frameCapacity: AVAudioFrameCount(n))!
                        chunk.frameLength = AVAudioFrameCount(n)
                        memcpy(chunk.floatChannelData![0], audio.floatChannelData![0] + off, n * 4)
                        off += n
                        // Deliver the buffer when its audio has actually elapsed.
                        let wait = began.addingTimeInterval(Double(off) / audio.format.sampleRate).timeIntervalSinceNow
                        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                        feed(chunk)
                    }
                }
                try await feedThrough(stopFrame)
                let stopped = Date()
                var captureClosedState: Dictation.State?
                var captureClosedAt: Date?
                let stopTask = Task { @MainActor in
                    let text = await d.stopAndTranscribe {
                        captureClosedState = d.state
                        captureClosedAt = Date()
                    }
                    return (text, Date().timeIntervalSince(stopped) * 1000)
                }
                while d.state == .listening { await Task.yield() }
                // A second stop while finishing must be ignored, not cut capture.
                let secondStop = await d.stopAndTranscribe()
                try await feedThrough(Int(audio.frameLength))
                let stoppedResult = await stopTask.value
                let text = stoppedResult.0 ?? ""
                let expected = Prefs.shared.removeFillers ? Fillers.clean(full.text) : full.text
                let extraFrames = d.lastStopCapturedFrames - stopFrame
                let same = words(text) == words(expected)
                let cueBeforeDecode = captureClosedState == .transcribing
                    && captureClosedAt.map { $0.timeIntervalSince(stopped) * 1000 < stoppedResult.1 } == true
                let passed = same && extraFrames > 0 && secondStop == nil && cueBeforeDecode
                print(cueBeforeDecode ? "capture-close cue precedes final decode" : "CAPTURE CUE FAILED")
                print(String(format: "stop at %.2fs; captured %.2fs after press; %.0f ms total",
                             Double(stopFrame) / audio.format.sampleRate,
                             Double(extraFrames) / audio.format.sampleRate,
                             stoppedResult.1))
                print("pasted: \(text)\nfull:   \(expected)\npath:   \(d.lastStop)")
                print(passed ? "ENDING CAPTURE PASS" : "ENDING CAPTURE FAILED")
                exit(passed ? 0 : 1)
            } catch {
                print("dictending FAILED: \(error)"); exit(1)
            }
        }
        dispatchMain()
    }

    static func runBench(path: String, model: BatchEar.Model) -> Never {
        Task {
            do {
                let audio = try loadMicLike(path)
                let total = Double(audio.frameLength) / 48_000
                print(String(format: "audio: %.1fs  model: %@", total, model.rawValue))
                let asr = try await BatchEar.load(model)
                func pass(_ buf: AVAudioPCMBuffer) async throws -> (Double, String) {
                    let t = Date()
                    let r = try await asr.transcribe(buf)
                    return (Date().timeIntervalSince(t), r.text)
                }
                _ = try await pass(prefix(audio, seconds: 5))   // warm-up
                for secs in [5.0, 15, 30, 60, 120, 180] where secs <= total + 0.01 {
                    let b = prefix(audio, seconds: secs)
                    var times: [Double] = []
                    for _ in 0..<3 { times.append(try await pass(b).0) }
                    times.sort()
                    print(String(format: "  %5.0fs utterance: pass median %4.0f ms  (min %4.0f, max %4.0f)",
                                 secs, times[1] * 1000, times[0] * 1000, times[2] * 1000))
                }
                exit(0)
            } catch {
                print("dictbench FAILED: \(error)"); exit(1)
            }
        }
        dispatchMain()
    }
}
