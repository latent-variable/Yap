import Foundation

/// `Yap --wordtest <passages.txt> <out dir> <port> <speed> <engine:voice>...`
///
/// Reads every line of the file in every voice through the real stream, player and
/// `ReadTracker`, muted, against a sidecar on `port`. For each it writes what came out
/// of the player (`.f32`, 24 kHz) and a JSON with every word reported and the moment it
/// was reported, in seconds of that recording. Whoever compares the two needs nothing
/// from Yap: that is the point.
enum WordProbe {
    private final class Tape: @unchecked Sendable {
        private let lock = NSLock()
        private var audio: [Float] = []
        private var began: Double?
        private var ended = false
        /// The stream has handed over everything.
        func over() { lock.lock(); ended = true; lock.unlock() }
        var isOver: Bool { lock.lock(); defer { lock.unlock() }; return ended }
        func add(_ x: [Float], _ at: Double) {
            lock.lock(); defer { lock.unlock() }
            if began == nil { began = at }
            // Placed by its time, so a gap in the taps stays a gap.
            let from = max(audio.count, Int((at - began!) * 24000))
            if from - audio.count > 48 { audio += [Float](repeating: 0, count: from - audio.count) }
            audio += x
        }
        var taken: ([Float], Double) { lock.lock(); defer { lock.unlock() }; return (audio, began ?? 0) }
    }

    static func run(_ args: [String]) -> Never {
        guard args.count >= 5, let port = Int(args[2]), let speed = Float(args[3]),
              let file = try? String(contentsOfFile: args[0], encoding: .utf8) else {
            print("usage: --wordtest passages.txt outdir port speed engine:voice..."); exit(2)
        }
        let passages = file.split(separator: "\n").map(String.init), out = URL(fileURLWithPath: args[1])
        Task {
            var client = BackendClient()
            client.base = URL(string: "http://127.0.0.1:\(port)")!
            for voice in args[4...] {
                let parts = voice.split(separator: ":").map(String.init)
                for (n, sent) in passages.enumerated() {
                    do { try await one(client, sent, engine: parts[0], voice: parts[1], speed: speed, to: out.appending(path: "\(parts[0]).\(parts[1]).\(speed).\(n)")) }
                    catch { print("FAILED \(voice) \(n): \(error)"); exit(1) }
                }
            }
            exit(0)
        }
        dispatchMain()
    }

    private static func one(_ client: BackendClient, _ sent: String, engine: String, voice: String, speed: Float, to base: URL) async throws {
        let cleaned = Preprocess.clean(sent, options: Preprocess.options(for: .general), custom: [])
        let player = AudioPlayer(), tape = Tape(), tracker = ReadTracker(sent: sent, cleaned: cleaned)
        player.overhear(tape.add)
        try player.start(volume: 1, pitchCents: 0, rate: speed)
        let asked = ProcessInfo.processInfo.systemUptime
        let stream = Task {
            try await client.streamPCM(text: cleaned, voice: voice, speed: 1, engine: engine, onMark: tracker.mark) { player.feed($0); tracker.audio($0) }
            player.flush()
            tape.over()
        }
        var told: [[String: Any]] = [], last: WordPlace??, first: Double?, done = false
        while !done {
            let heard = player.heardSeconds
            if heard > 0, first == nil { first = ProcessInfo.processInfo.systemUptime - asked }
            if heard > 0, let place = tracker.word(at: heard), last != .some(place) {
                last = .some(place)
                told.append(["at": ProcessInfo.processInfo.systemUptime, "from": place?.from ?? -1, "to": place?.to ?? -1, "rough": place?.rough ?? false])
            }
            if tape.isOver, !player.hasQueued { done = true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await stream.value
        try await Task.sleep(nanoseconds: 300_000_000)
        player.stop()
        let (audio, began) = tape.taken
        for i in told.indices { told[i]["at"] = (told[i]["at"] as! Double) - began }
        try audio.withUnsafeBytes { Data($0) }.write(to: base.appendingPathExtension("f32"))
        let json: [String: Any] = ["sent": sent, "speed": speed, "first": first ?? -1, "told": told,
                                   "starts": tracker.starts.map { [$0.word, $0.start, $0.sure] as [Any] }]
        try JSONSerialization.data(withJSONObject: json).write(to: base.appendingPathExtension("json"))
        print(base.lastPathComponent, String(format: "first sound %.2f s, %d words told", first ?? -1, told.count))
    }
}
