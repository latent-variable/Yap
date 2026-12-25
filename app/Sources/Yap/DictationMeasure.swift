import AVFoundation
import FluidAudio
import Foundation

/// `Yap --dictmeasure <LibriSpeech dir> [--kinds a,b] [--workers N] [--busy N] [--cut-start ms] [--verbose]`
///
/// Recorded speech with known text through the real `Dictation` session (queues,
/// pump, preview loop, stop path), fed in real time as the mic would. Reports, per
/// kind of dictation: word errors, words lost at the start, at the end and in the
/// middle, and the time from the stop press to the text.
/// `scripts/dictation_measure.sh` fetches the speech and runs it. No microphone.
///
/// Sessions are split over `--workers` processes (default 6) so a run takes a minute
/// or two. They share the Neural Engine, so read words from such a run, and delay
/// from `--delay`.
enum DictationMeasure {
    struct Clip { let audio: URL; let words: [String]; let chapter: String }

    struct Kind {
        let name: String
        let sessions: Int
        /// Seconds of speech to gather, from consecutive utterances of one reader.
        let seconds: Double
        /// Room noise between utterances.
        var pause = 0.3
        var gainDB: Float = 0
        /// Broadband noise in dBFS; -60 is a quiet room.
        var noiseDB: Float = -60
        /// The stop press, relative to the end of the last word.
        var press = 0.2
        /// The last half second said more quietly, as people trail off.
        var endDB: Float = 0
        /// Feed faster than real time, where only the words matter: the 0.6 s after
        /// the press then holds more audio, so never for a kind about the ending.
        var speed = 1.0
    }

    static let kinds: [Kind] = [
        Kind(name: "short", sessions: 14, seconds: 3),
        Kind(name: "medium", sessions: 8, seconds: 25, speed: 3),
        Kind(name: "pauses", sessions: 8, seconds: 20, pause: 4, speed: 3),
        Kind(name: "quiet", sessions: 5, seconds: 20, gainDB: -25, speed: 3),
        Kind(name: "noisy", sessions: 5, seconds: 20, noiseDB: -38, speed: 3),
        Kind(name: "earlystop", sessions: 14, seconds: 6, press: -0.25),
        Kind(name: "trailoff", sessions: 14, seconds: 6, press: -0.25, endDB: -18),
        Kind(name: "long", sessions: 3, seconds: 90, speed: 4),
        // Only when asked for (`--delay`), in real time.
        Kind(name: "delay", sessions: 7, seconds: 5),
        Kind(name: "delaylong", sessions: 2, seconds: 45),
        Kind(name: "over3min", sessions: 2, seconds: 200, speed: 5),
    ]

    // MARK: - scoring

    static let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                       "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"]
    static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    static func spell(_ n: Int) -> [String] {
        if n < 20 { return [ones[n]] }
        if n < 100 { return [tens[n / 10]] + (n % 10 > 0 ? [ones[n % 10]] : []) }
        if n < 1000 { return [ones[n / 100], "hundred"] + (n % 100 > 0 ? spell(n % 100) : []) }
        if n < 1_000_000 { return spell(n / 1000) + ["thousand"] + (n % 1000 > 0 ? spell(n % 1000) : []) }
        return [String(n)]
    }

    /// The same words written two ways ("Mr. 18" / "MISTER EIGHTEEN") are not errors.
    static func words(_ s: String) -> [String] {
        let same = ["mr": "mister", "mrs": "missus", "dr": "doctor", "st": "saint", "ok": "okay"]
        return s.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .flatMap { w -> [String] in
                let t = w.replacingOccurrences(of: "'", with: "")
                if t.isEmpty { return [] }
                if let n = Int(t), n >= 0 { return spell(n) }
                return [same[t] ?? t]
            }
    }

    struct Score: Codable, Equatable {
        var words = 0, wrong = 0, extra = 0, missing = 0
        var lostStart = 0, lostEnd = 0
        /// Words missing in runs of three or more away from both ends: a dropped
        /// stretch, not a misheard word.
        var lostMiddle = 0
        var errors: Int { wrong + extra + missing }

        static func + (a: Score, b: Score) -> Score {
            Score(words: a.words + b.words, wrong: a.wrong + b.wrong, extra: a.extra + b.extra,
                  missing: a.missing + b.missing, lostStart: a.lostStart + b.lostStart,
                  lostEnd: a.lostEnd + b.lostEnd, lostMiddle: a.lostMiddle + b.lostMiddle)
        }
    }

    /// Word-level edit distance, then where the missing words sit. Pure, so
    /// `--selftest` covers it.
    static func score(said: [String], got: [String]) -> Score { align(said: said, got: got).score }

    /// For each said word, whether anything was heard in its place.
    static func matched(said: [String], got: [String]) -> [Bool] { align(said: said, got: got).missing.map { !$0 } }

    private static func align(said: [String], got: [String]) -> (score: Score, missing: [Bool]) {
        let n = said.count, m = got.count
        var d = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = i }
        for j in 0...m { d[0][j] = j }
        if n > 0, m > 0 {
            for i in 1...n { for j in 1...m {
                d[i][j] = min(d[i - 1][j - 1] + (said[i - 1] == got[j - 1] ? 0 : 1), d[i - 1][j] + 1, d[i][j - 1] + 1)
            } }
        }
        var s = Score(words: n)
        var missing = [Bool](repeating: false, count: n)
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0, j > 0, said[i - 1] == got[j - 1], d[i][j] == d[i - 1][j - 1] { i -= 1; j -= 1 }
            else if i > 0, d[i][j] == d[i - 1][j] + 1 { missing[i - 1] = true; s.missing += 1; i -= 1 }
            else if i > 0, j > 0, d[i][j] == d[i - 1][j - 1] + 1 { s.wrong += 1; i -= 1; j -= 1 }
            else { s.extra += 1; j -= 1 }
        }
        s.lostStart = missing.prefix(while: { $0 }).count
        if s.lostStart < n { s.lostEnd = missing.reversed().prefix(while: { $0 }).count }
        var run = 0
        for k in s.lostStart..<max(s.lostStart, n - s.lostEnd) {
            if missing[k] { run += 1 } else { if run >= 3 { s.lostMiddle += run }; run = 0 }
        }
        return (s, missing)
    }

    /// The longest run of said words with nothing heard for them.
    static func longestLoss(said: [String], got: [String]) -> Int {
        var best = 0, i = 0
        let hit = matched(said: said, got: got)
        while i < hit.count {
            var j = i
            while j < hit.count, !hit[j] { j += 1 }
            best = max(best, j - i)
            i = j + 1
        }
        return best
    }

    // MARK: - material

    /// Read aloud, "1704" has several right spellings, so clips with a number of ten
    /// or more are left out instead of scored by luck.
    static let ambiguous = Set(ones[10...] + tens.dropFirst(2) + ["hundred", "thousand", "million"])

    static func clips(in dir: String) throws -> [Clip] {
        let root = URL(fileURLWithPath: dir)
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var out: [Clip] = []
        for case let f as URL in e where f.lastPathComponent.hasSuffix(".trans.txt") {
            for line in try String(contentsOf: f, encoding: .utf8).split(separator: "\n") {
                guard let sp = line.firstIndex(of: " ") else { continue }
                let id = String(line[..<sp]), said = words(String(line[sp...]))
                if said.contains(where: ambiguous.contains) { continue }
                out.append(Clip(audio: f.deletingLastPathComponent().appending(path: id + ".flac"),
                                words: said, chapter: f.deletingPathExtension().lastPathComponent))
            }
        }
        return out.sorted { $0.audio.lastPathComponent < $1.audio.lastPathComponent }
    }

    /// Frames of the first and last 10 ms window within 35 dB of the clip's peak window.
    static func speechBounds(_ b: AVAudioPCMBuffer) -> (Int, Int) {
        let dbs = SpeechGate.windowDBs(b), win = Int(b.format.sampleRate / 100)
        guard let top = dbs.max(), let a = dbs.firstIndex(where: { $0 > top - 35 }),
              let z = dbs.lastIndex(where: { $0 > top - 35 }) else { return (0, Int(b.frameLength)) }
        return (a * win, min((z + 1) * win, Int(b.frameLength)))
    }

    struct Session: @unchecked Sendable { let audio: AVAudioPCMBuffer; let said: [String]; let lastWordEnd: Int
        /// Each utterance: its words and the frames it sits between.
        var parts: [(words: [String], from: Int, to: Int)] = []
    }

    /// `index` walks the readers, so no kind leans on one voice.
    static func session(_ k: Kind, index: Int, chapters: [[Clip]], cutStart: Double) throws -> Session {
        let chapter = chapters[(index * 7) % chapters.count]
        var at = (index * 3) % chapter.count
        var said: [String] = [], samples: [Float] = [], parts: [(words: [String], from: Int, to: Int)] = []
        var speech = 0.0, lastEnd = 0
        let rate = 48_000.0
        while speech < k.seconds {
            let c = chapter[at % chapter.count]
            at += 1
            let b = try DictationProbe.loadMicLike(c.audio.path)
            let (from, to) = speechBounds(b)
            if !samples.isEmpty { samples += [Float](repeating: 0, count: Int(k.pause * rate)) }
            let base = samples.count
            // From just before the first sound, so the start is as tight as someone
            // who talks the moment the mic opens.
            let start = max(0, from - Int(0.05 * rate))
            samples += UnsafeBufferPointer(start: b.floatChannelData![0] + start, count: Int(b.frameLength) - start)
            lastEnd = base + to - start
            speech += Double(to - from) / rate
            said += c.words
            parts.append((c.words, base, lastEnd))
        }
        let gain = pow(10, k.gainDB / 20), noise = pow(10, k.noiseDB / 20) * 1.732 * 2
        if k.endDB != 0 { for i in max(0, lastEnd - Int(0.5 * rate))..<samples.count { samples[i] *= pow(10, k.endDB / 20) } }
        samples += [Float](repeating: 0, count: Int(3 * rate))   // the room after the last word
        let cut = Int(cutStart * rate)
        var x: UInt32 = UInt32(index + 1)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count - cut))!
        out.frameLength = out.frameCapacity
        for i in cut..<samples.count {
            x = x &* 1_664_525 &+ 1_013_904_223
            out.floatChannelData![0][i - cut] = samples[i] * gain + (Float(x >> 8) / Float(1 << 24) - 0.5) * noise
        }
        return Session(audio: out, said: said, lastWordEnd: lastEnd - cut, parts: parts.map { ($0.words, $0.from - cut, $0.to - cut) })
    }

    /// Hand the audio over in real time from its own thread, as the mic tap does,
    /// until the session stops wanting it.
    private static func play(_ s: Session, speed: Double, into feed: @escaping @Sendable (AVAudioPCMBuffer) -> Void) -> Task<Void, Never> {
        Task.detached(priority: .high) {
            let began = Date(), total = Int(s.audio.frameLength), rate = s.audio.format.sampleRate
            var off = 0
            while off < total, !Task.isCancelled {
                let n = min(4096, total - off)
                let chunk = AVAudioPCMBuffer(pcmFormat: s.audio.format, frameCapacity: AVAudioFrameCount(n))!
                chunk.frameLength = AVAudioFrameCount(n)
                memcpy(chunk.floatChannelData![0], s.audio.floatChannelData![0] + off, n * 4)
                off += n
                let wait = began.addingTimeInterval(Double(off) / rate / speed).timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                feed(chunk)
            }
        }
    }

    // MARK: - run

    /// One finished session, as a worker hands it to the parent.
    struct Outcome: Codable { let kind: String; let index: Int; let score: Score; let ms: Double; let stop: String; let said: String; let got: String }

    static func run(dir: String, args: [String]) -> Never {
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        let only = value("--kinds").map { Set($0.split(separator: ",").map(String.init)) }
        // Longest first, dealt round the workers.
        let jobs = kinds.filter { only?.contains($0.name) ?? (!$0.name.hasPrefix("delay")) }
            .flatMap { k in (0..<k.sessions).map { (kind: k, index: $0) } }
            .sorted { $0.kind.seconds / $0.kind.speed > $1.kind.seconds / $1.kind.speed }
        if let shard = value("--shard")?.split(separator: "/").compactMap({ Int($0) }), shard.count == 2 {
            Log.toFile = false   // the owner's log is for the owner's dictations
            let mine = jobs.enumerated().filter { $0.offset % shard[1] == shard[0] }.map(\.element)
            work(dir: dir, jobs: mine, cut: (Double(value("--cut-start") ?? "") ?? 0) / 1000)
        }
        for _ in 0..<(Int(value("--busy") ?? "") ?? 0) {
            Thread.detachNewThread {   // a neighbour copying memory flat out
                var a = [UInt8](repeating: 1, count: 64 << 20), b = a
                while true { a.withUnsafeBytes { s in b.withUnsafeMutableBytes { $0.copyMemory(from: s) } }; swap(&a, &b) }
            }
        }
        let workers = max(1, min(Int(value("--workers") ?? "") ?? 6, jobs.count))
        var running: [(Process, FileHandle)] = []
        for w in 0..<workers {
            let p = Process(), out = Pipe()
            p.executableURL = Bundle.main.executableURL
            p.arguments = Array(args.dropFirst()) + ["--shard", "\(w)/\(workers)"]
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { print("dictmeasure FAILED: \(error)"); exit(1) }
            running.append((p, out.fileHandleForReading))
        }
        var done: [Outcome] = []
        for (p, out) in running {
            let data = out.readDataToEndOfFile()
            p.waitUntilExit()
            done += data.split(separator: 10).compactMap { try? JSONDecoder().decode(Outcome.self, from: $0) }
        }
        print("workers: \(workers)   " + args.dropFirst(3).joined(separator: " "))
        print("kind        n  words  err%  | lost: start  middle  end | stop ms: p50   p90   max | path")
        for k in kinds { report(k.name, done.filter { $0.kind == k.name }.sorted { $0.index < $1.index }, verbose: args.contains("--verbose")) }
        report("ALL", done, verbose: false)
        // A worker that died must not read as a clean score.
        if done.count != jobs.count { print("FAILED: \(done.count) of \(jobs.count) sessions finished"); exit(1) }
        exit(0)
    }

    /// `Yap --dictsweep <LibriSpeech dir> <i/n>`: does the batch model drop a phrase
    /// depending only on where a decode starts or stops? A live session decodes at
    /// whatever length it happens to have reached, so a rare drop hides from single
    /// runs. No real-time feed: every session is cut at many lengths ("grow", as a
    /// preview) and many starts ("tail", as the final segment).
    static func sweep(dir: String, shard: String) -> Never {
        Log.toFile = false
        let sh = shard.split(separator: "/").compactMap { Int($0) }
        Task { @MainActor in
            do {
                let chapters = Dictionary(grouping: try clips(in: dir), by: \.chapter).sorted { $0.key < $1.key }.map(\.value)
                let asr = AsrManager(config: .default)
                try await asr.loadModels(try await AsrModels.downloadAndLoad(version: .v2))
                let jobs = kinds.filter { ["medium", "pauses", "quiet", "noisy"].contains($0.name) }
                    .flatMap { k in (0..<k.sessions).map { (k, $0) } }
                for (n, (k, i)) in jobs.enumerated() where n % sh[1] == sh[0] {
                    let s = try session(k, index: i, chapters: chapters, cutStart: 0)
                    let rate = s.audio.format.sampleRate, end = s.lastWordEnd + Int(0.4 * rate)
                    var tried = [0, 0], alone = [0, 0], dropped = [0, 0], repairs = 0, worse = 0, cuts: [String] = []
                    for step in 0..<40 {
                        let f = Double(step) / 40
                        for mode in 0...1 {
                            let from = mode == 0 ? 0 : Int(f * Double(end - Int(7 * rate)))
                            let to = mode == 0 ? Int(8 * rate) + Int(f * Double(end - Int(8 * rate))) : end
                            guard let part = BufferQueue.concat([DictationProbe.prefix(s.audio, seconds: Double(to) / rate)], from: from) else { continue }
                            // Only utterances wholly inside the cut: a fragment at its edge
                            // would otherwise match some far-off word.
                            let inside = s.parts.filter { $0.from >= from && $0.to + Int(0.3 * rate) <= to }.flatMap(\.words)
                            guard !inside.isEmpty else { continue }
                            let r = try await DictationHoles.transcribe(part, with: asr)
                            let lost = longestLoss(said: inside, got: words(r.text))
                            tried[mode] += 1
                            if longestLoss(said: inside, got: words(r.first)) >= 3 { alone[mode] += 1 }
                            if r.filled > 0 {
                                repairs += 1
                                if score(said: s.said, got: words(r.text)).errors > score(said: s.said, got: words(r.first)).errors {
                                    worse += 1
                                    if ProcessInfo.processInfo.environment["YAP_SHOW"] != nil {
                                        print("## \(k.name) \(i) \(Double(from) / rate)-\(Double(to) / rate)\n  first \(r.first)\n  fixed \(r.text)")
                                    }
                                }
                            }
                            if lost >= 3 { dropped[mode] += 1; cuts.append(String(format: "%@%.1f-%.1f:%d", mode == 0 ? "g" : "t", Double(from) / rate, Double(to) / rate, lost)) }
                        }
                    }
                    print("\(k.name) \(i) \(String(format: "%.0fs", Double(end) / rate)) model grow \(alone[0]) tail \(alone[1]) repaired grow \(dropped[0])/\(tried[0]) tail \(dropped[1])/\(tried[1]) repairs \(repairs) worse \(worse) \(cuts.prefix(14).joined(separator: " "))")
                    fflush(stdout)
                }
                exit(0)
            } catch { print("dictsweep FAILED: \(error)"); exit(1) }
        }
        dispatchMain()
    }

    private static func work(dir: String, jobs: [(kind: Kind, index: Int)], cut: Double) -> Never {
        Task { @MainActor in
            do {
                let chapters = Dictionary(grouping: try clips(in: dir), by: \.chapter).sorted { $0.key < $1.key }.map(\.value)
                guard !chapters.isEmpty else { exit(2) }
                let d = Dictation()
                await d.loadModelAwaiting(.english)
                await d.awaitFinalModel()
                for (k, i) in jobs {
                    let s = try session(k, index: i, chapters: chapters, cutStart: cut)
                    let feed = try await d.startSimulated(format: s.audio.format)
                    let press = (Double(s.lastWordEnd) / s.audio.format.sampleRate + k.press) / k.speed
                    let feeder = play(s, speed: k.speed, into: feed)
                    try await Task.sleep(nanoseconds: UInt64(press * 1e9))
                    let t = Date()
                    let text = await d.stopAndTranscribe() ?? ""
                    let ms = Date().timeIntervalSince(t) * 1000
                    feeder.cancel(); await feeder.value
                    let o = Outcome(kind: k.name, index: i, score: score(said: s.said, got: words(text)), ms: ms, stop: d.lastStop,
                                    said: s.said.joined(separator: " "), got: words(text).joined(separator: " "))
                    FileHandle.standardOutput.write(try JSONEncoder().encode(o) + Data([10]))
                }
                exit(0)
            } catch { exit(1) }
        }
        dispatchMain()
    }

    private static func report(_ name: String, _ all: [Outcome], verbose: Bool) {
        guard !all.isEmpty else { return }
        let s = all.map(\.score).reduce(Score(), +)
        // A session fed faster than real time has more to catch up on at the stop
        // than a real one, so its delay means nothing and is not shown.
        let live = Set(kinds.filter { $0.speed == 1 }.map(\.name))
        let v = all.filter { live.contains($0.kind) }.map(\.ms).sorted()
        func q(_ p: Double) -> String { v.isEmpty ? "    -" : String(format: "%5.0f", v[min(v.count - 1, Int(p * Double(v.count)))]) }
        let paths = Dictionary(grouping: all, by: { $0.stop.components(separatedBy: " in ").first ?? "?" }).mapValues(\.count)
        print(name.padding(toLength: 10, withPad: " ", startingAt: 0)
              + String(format: "%3d %6d %5.1f  |       %5d  %6d %4d |        ",
                       all.count, s.words, 100 * Double(s.errors) / Double(max(s.words, 1)),
                       s.lostStart, s.lostMiddle, s.lostEnd)
              + "\(q(0.5)) \(q(0.9)) \(q(1)) | "
              + (name == "ALL" ? "" : paths.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")))
        for o in all where verbose && o.score.errors > 0 {
            print("   #\(o.index) \(o.stop)\n     said: \(o.said)\n     got:  \(o.got)")
        }
        fflush(stdout)
    }
}
