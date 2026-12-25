import FluidAudio
import Foundation

/// Places words we already know in audio Yap has just made, for an engine that cannot
/// say when it speaks each one (Pocket). The dictation model listens to the audio, on
/// this Mac, and only its times are used, never its words.
///
/// It never downloads: without an English dictation model on disk the times stay the
/// estimate they were.
actor WordEar {
    static let shared = WordEar()
    private var loading: Task<AsrManager?, Error>?
    private var idle: Task<Void, Never>?
    /// Holding the model costs memory, so it goes when nothing has been read for a while.
    private static let keepSeconds: UInt64 = 300
    /// The model hears in steps of 80 ms and names a word this long before it begins:
    /// the median over three Pocket voices against a forced aligner. Measure it again
    /// when the model or FluidAudio changes.
    private static let early = 0.07

    /// When each of `words` starts in `samples` (24 kHz), in seconds; nil for a word it
    /// did not hear. Nil for all of them when there is no model or it fails.
    @Sendable static func starts(_ samples: [Float], _ words: [String]) async -> [Double?]? {
        await shared.heard(samples).map { match(words, $0) }
    }

    struct Heard: Equatable { var text: String; var start: Double }

    /// The one place that touches the speech model's token times.
    private func heard(_ samples: [Float]) async -> [Heard]? {
        do {
            guard let asr = try await model() else { return nil }
            var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            let result = try await asr.transcribe(Self.to16k(samples), decoderState: &state, language: nil)
            var out: [Heard] = []
            for t in result.tokenTimings ?? [] {
                let piece = t.token.replacingOccurrences(of: "▁", with: " ")
                if piece.hasPrefix(" ") || out.isEmpty { out.append(Heard(text: "", start: t.startTime + Self.early)) }
                out[out.count - 1].text += piece.trimmingCharacters(in: .whitespaces)
            }
            return out
        } catch {
            Log.write("word places: the speech model failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func model() async throws -> AsrManager? {
        idle?.cancel()
        idle = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: Self.keepSeconds * 1_000_000_000)) != nil else { return }
            await self?.drop()
        }
        // One load, however many pieces of audio are waiting for it.
        let task = loading ?? Task { try await Self.load() }
        loading = task
        do {
            let asr = try await task.value
            if asr == nil { loading = nil }   // a model may be installed later
            return asr
        } catch {
            loading = nil
            throw error
        }
    }

    private static func load() async throws -> AsrManager? {
        for version in [AsrModelVersion.v2, .v3] {
            let folder = AsrModels.defaultCacheDirectory(for: version)
            guard AsrModels.modelsExist(at: folder, version: version) else { continue }
            let manager = AsrManager(config: .default)
            try await manager.loadModels(try await AsrModels.load(from: folder, version: version))
            return manager
        }
        return nil
    }

    private func drop() { loading = nil }

    /// 24 kHz to 16 kHz: every third output pair from three inputs, enough for speech.
    private static func to16k(_ x: [Float]) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(max(16000, x.count * 2 / 3 + 2))
        var i = 0
        while i + 2 < x.count {
            out.append(x[i])
            out.append((x[i + 1] + x[i + 2]) / 2)
            i += 3
        }
        // The model refuses less than a second.
        if out.count < 16000 { out += [Float](repeating: 0, count: 16000 - out.count) }
        return out
    }

    /// Known words against heard ones, in order: the best total likeness wins, and a
    /// pair that is not alike counts as not heard.
    static func match(_ words: [String], _ heard: [Heard]) -> [Double?] {
        let a = words.map(key), b = heard.map { key($0.text) }
        var best = [[Double]](repeating: [Double](repeating: 0, count: b.count + 1), count: a.count + 1)
        var like = [[Double]](repeating: [Double](repeating: 0, count: b.count), count: a.count)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                let l = likeness(a[i], b[j])
                like[i][j] = l >= 0.5 ? l : -1
                best[i][j] = max(best[i + 1][j], best[i][j + 1], best[i + 1][j + 1] + like[i][j])
            }
        }
        var out = [Double?](repeating: nil, count: a.count), i = 0, j = 0
        while i < a.count && j < b.count {
            if like[i][j] > 0 && best[i][j] == best[i + 1][j + 1] + like[i][j] { out[i] = heard[j].start; i += 1; j += 1 }
            else if best[i][j] == best[i + 1][j] { i += 1 } else { j += 1 }
        }
        return out
    }

    private static func key(_ s: String) -> [Character] { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// 1 for the same word, 0 for nothing in common.
    private static func likeness(_ a: [Character], _ b: [Character]) -> Double {
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1 }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let next = min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = row[j]
                row[j] = next
            }
        }
        return 1 - Double(row[b.count]) / Double(max(a.count, b.count))
    }
}
