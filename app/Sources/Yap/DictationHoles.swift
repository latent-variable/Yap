import AVFoundation
import FluidAudio

/// The batch model sometimes skips a whole phrase and says nothing about it: about
/// one decode in 40 of those that start in mid-speech, as the final segment and a
/// long dictation's later passes do (`--dictsweep`). A skipped phrase leaves a hole,
/// speech in the recording with no words against it, so look for one and listen to
/// that piece again. Loudness here only ever asks for more listening.
enum DictationHoles {
    struct Hole: Equatable { let from: Double; let to: Double }

    /// Shortest silence between words worth a look.
    static let minGap = 0.7
    /// Speech needed inside it: longer than a click, a breath or a word's own tail.
    static let minSpeech = 0.35
    /// Fewest words a repair may add. The model skips whole phrases; one or two words
    /// found in a short gap are nearly always a neighbour misheard.
    static let minWords = 3
    /// Most pieces listened to again in one pass; each costs about 80 ms.
    static let maxHoles = 3

    struct Word: Equatable {
        var tokens: [TokenTiming]
        var start: Double { tokens[0].startTime }
        /// The model stretches a word over whatever follows it, even between two of
        /// its own pieces, so its end is taken from where its pieces stop being close.
        var end: Double {
            var last = tokens[0]
            for t in tokens.dropFirst() { if t.startTime - last.startTime >= minGap { break }; last = t }
            return min(last.endTime, last.startTime + 0.3)
        }
        var key: String { DictationTail.key(tokens.map(\.token).joined()) }
        static func == (a: Word, b: Word) -> Bool { a.start == b.start && a.key == b.key }
    }

    static func words(_ timings: [TokenTiming]) -> [Word] {
        var out: [Word] = []
        for t in timings {
            if t.token.first?.isWhitespace == true || out.isEmpty { out.append(Word(tokens: [t])) }
            else { out[out.count - 1].tokens.append(t) }
        }
        return out
    }

    /// Stretches with no words and clear speech, largest first. `loud` has one entry
    /// per 10 ms.
    static func find(_ words: [Word], loud: [Bool]) -> [Hole] {
        let edges = [0.0] + words.map(\.end), starts = words.map(\.start) + [Double(loud.count) / 100]
        var out: [Hole] = []
        for (a, b) in zip(edges, starts) where b - a >= minGap {
            let i = max(0, Int(a * 100)), j = min(loud.count, Int(b * 100))
            guard i < j, Double(loud[i..<j].filter { $0 }.count) / 100 >= minSpeech else { continue }
            out.append(Hole(from: a, to: b))
        }
        return Array(out.sorted { $0.to - $0.from > $1.to - $1.from }.prefix(maxHoles))
    }

    /// Put the words heard inside `hole` where they belong. The neighbours are heard
    /// again too, and their times differ a little from one decode to the next, so
    /// what matches them word for word is theirs and is not said twice.
    static func fill(_ words: [Word], hole: Hole, with heard: [Word]) -> [Word] {
        let at = words.firstIndex { $0.start >= hole.to - 0.001 } ?? words.count
        var new = heard.filter { $0.start >= hole.from - 0.1 && $0.start < hole.to - 0.05 && !$0.key.isEmpty }
        let before = words[..<at].suffix(8).map(\.key), after = words[at...].prefix(8).map(\.key)
        let keys = new.map(\.key)
        let head = (0...min(before.count, keys.count)).last { Array(before.suffix($0)) == Array(keys.prefix($0)) } ?? 0
        new.removeFirst(head)
        let rest = new.map(\.key)
        let tail = (0...min(after.count, rest.count)).last { Array(after.prefix($0)) == Array(rest.suffix($0)) } ?? 0
        new.removeLast(tail)
        return Array(words[..<at]) + new + Array(words[at...])
    }

    static func text(_ words: [Word]) -> String {
        words.flatMap(\.tokens).map(\.token).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Decode, then listen again to any hole. `first` is the decode as it came.
    static func transcribe(_ audio: AVAudioPCMBuffer, with asr: AsrManager) async throws
        -> (text: String, timings: [TokenTiming], filled: Int, first: String) {
        let whole = try await decode(audio, with: asr)
        let text = whole.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let timings = whole.tokenTimings ?? []
        let dbs = SpeechGate.windowDBs(audio), rate = audio.format.sampleRate
        let win = max(Int(rate / 100), 1)
        var all = words(timings), filled = 0
        // Timings that do not spell the text cannot be edited safely.
        guard Self.text(all) == text,
              let th = SpeechGate.threshold(dbs.enumerated().map { .init(endFrame: ($0.offset + 1) * win, db: $0.element) })
        else { return (text, timings, 0, text) }
        for hole in find(all, loud: dbs.map { $0 >= th }) {
            // Where a decode starts and stops decides what it skips, so every try is
            // cut differently; the last is in two halves, split where it is quietest.
            var tries = [[(hole.from - 1, hole.to + 0.6)], [(hole.from - 0.2, hole.to + 0.3)]]
            if hole.to - hole.from > 4 {
                let m = quietest(dbs, from: hole.from + 1.5, to: hole.to - 1.5)
                tries.append([(hole.from - 0.2, m), (m, hole.to + 0.3)])
            }
            for pieces in tries {
                var heard: [Word] = []
                for (from, to) in pieces {
                    let from = max(0, from)
                    guard let piece = slice(audio, from: Int(from * rate), to: Int(to * rate)),
                          let again = try? await decode(piece, with: asr) else { continue }
                    heard += words((again.tokenTimings ?? []).enumerated().map { i, t in
                        // A decode's first word has no leading space of its own.
                        let lead = i == 0 && t.token.first?.isWhitespace != true ? " " : ""
                        return TokenTiming(token: lead + t.token, tokenId: t.tokenId, startTime: t.startTime + from,
                                           endTime: t.endTime + from, confidence: t.confidence)
                    })
                }
                let next = fill(all, hole: hole, with: heard)
                if next.count - all.count >= (all.isEmpty ? 1 : minWords) { all = next; filled += 1; break }
            }
        }
        return filled == 0 ? (text, timings, 0, text) : (Self.text(all), inOrder(all.flatMap(\.tokens)), filled, text)
    }

    private static func decode(_ b: AVAudioPCMBuffer, with asr: AsrManager) async throws -> ASRResult {
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        return try await asr.transcribe(b, decoderState: &state, language: nil)
    }

    /// Times from two decodes can cross by a few hundredths; `DictationTail` needs
    /// them in order.
    static func inOrder(_ timings: [TokenTiming]) -> [TokenTiming] {
        var last = 0.0
        return timings.map { t in
            last = max(last, t.startTime)
            return TokenTiming(token: t.token, tokenId: t.tokenId, startTime: last,
                               endTime: max(last, t.endTime), confidence: t.confidence)
        }
    }

    /// The middle of the quietest 200 ms between two times.
    static func quietest(_ dbs: [Float], from: Double, to: Double) -> Double {
        let i = max(0, Int(from * 100)), j = min(dbs.count, Int(to * 100)) - 20
        guard i < j else { return (from + to) / 2 }
        let best = (i..<j).min { dbs[$0..<($0 + 20)].max()! < dbs[$1..<($1 + 20)].max()! }!
        return Double(best + 10) / 100
    }

    private static func slice(_ b: AVAudioPCMBuffer, from: Int, to end: Int) -> AVAudioPCMBuffer? {
        let to = min(end, Int(b.frameLength))
        guard from < to, let s = b.floatChannelData, !b.format.isInterleaved,
              let out = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: AVAudioFrameCount(to - from)) else { return nil }
        out.frameLength = out.frameCapacity
        for c in 0..<Int(b.format.channelCount) { memcpy(out.floatChannelData![c], s[c] + from, (to - from) * MemoryLayout<Float>.size) }
        return out
    }
}
