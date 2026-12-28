import XCTest
@testable import Yap

/// Speech that is made slower than it is heard, through the real player, muted: where
/// does the sound stop, and for how long? In real time, about 45 seconds.
final class SpeechGapTests: XCTestCase {
    /// A phrase: 1.8 s of sound without a break, then 0.2 s of quiet.
    private static let sound = 1.8, quiet = 0.2, phrases = 6

    private static let phrase: [Data] = {
        let all = (0..<Int((sound + quiet) * 24000)).map { i -> Int16 in
            Double(i) < sound * 24000 ? Int16(12000 * sin(Double(i) * 2 * .pi * 220 / 24000)) : 0
        }
        return stride(from: 0, to: all.count, by: 4800).map { from in
            all[from..<min(all.count, from + 4800)].withUnsafeBytes { Data($0) }
        }
    }()

    private final class Tape: @unchecked Sendable {
        private let lock = NSLock()
        private var audio: [Float] = [], began: Double?
        func add(_ x: [Float], _ at: Double) {
            lock.lock(); defer { lock.unlock() }
            if began == nil { began = at }
            let from = Int((at - began!) * 24000)
            if from - audio.count > 48 { audio += [Float](repeating: 0, count: from - audio.count) }
            audio += x
        }
        var taken: (audio: [Float], began: Double) { lock.lock(); defer { lock.unlock() }; return (audio, began ?? 0) }
    }

    private struct Heard {
        var inside: [Double] = []    // silences in the middle of a phrase
        var between: [Double] = []   // what a pause between two phrases lasted too long
        var first = 0.0              // from the first piece to the first sound
        var sounded = 0.0
    }

    /// `pieces`: what arrives, and how long after the start.
    private func play(_ name: String, _ pieces: [(at: Double, data: Data)]) async throws -> Heard {
        let player = AudioPlayer(), tape = Tape()
        player.overhear(tape.add)
        do { try player.start(volume: 1, pitchCents: 0, rate: 1) }
        catch { throw XCTSkip("no sound output here: \(error)") }
        let zero = ProcessInfo.processInfo.systemUptime
        for p in pieces {
            let left = zero + p.at - ProcessInfo.processInfo.systemUptime
            if left > 0 { try await Task.sleep(nanoseconds: UInt64(left * 1e9)) }
            player.feed(p.data)
        }
        player.flush()
        while player.hasQueued { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 300_000_000)
        player.stop()

        var heard = Heard(), run = 0
        let (audio, began) = tape.taken
        for (i, x) in audio.enumerated() {
            if abs(x) < 0.003 { run += 1; continue }
            let silent = Double(run) / 24000
            if heard.sounded == 0 { heard.first = began + Double(i) / 24000 - zero }
            else if silent > 0.03 {
                let into = heard.sounded.truncatingRemainder(dividingBy: Self.sound)
                if min(into, Self.sound - into) > 0.1 { heard.inside.append(silent) }
                else if silent > Self.quiet + 0.05 { heard.between.append(silent - Self.quiet) }
            }
            if silent <= 0.03 { heard.sounded += silent }
            heard.sounded += 1.0 / 24000
            run = 0
        }
        func told(_ x: [Double]) -> String { String(format: "%d (%.2f s, longest %.2f)", x.count, x.reduce(0, +), x.max() ?? 0) }
        print("GAPS \(name): inside a phrase \(told(heard.inside)), between phrases \(told(heard.between)),",
              String(format: "first sound %.2f s, sounded %.1f s", heard.first, heard.sounded))
        return heard
    }

    func testPiecesThatComeEvenlyButTooSlowly() async throws {
        let all = (0..<Self.phrases).flatMap { _ in Self.phrase }
        let heard = try await play("even, 0.8x", all.enumerated().map { (Double($0.offset) * 0.25, $0.element) })
        XCTAssertEqual(heard.sounded, Self.sound * Double(Self.phrases), accuracy: 0.3, "all of it is heard")
        // The first phrase is played as it comes, so it alone can break off, once. The
        // backend never sends one like this: it sends whole sentences.
        XCTAssertLessThanOrEqual(heard.inside.count, 1, "it does not come in crumbs")
    }

    /// As the backend sends it: a whole sentence at once, then nothing until the next is made.
    func testSentencesThatComeTooSlowly() async throws {
        let heard = try await play("sentences, 0.8x", (0..<Self.phrases).flatMap { n in Self.phrase.map { (Double(n) * 2.5, $0) } })
        XCTAssertEqual(heard.sounded, Self.sound * Double(Self.phrases), accuracy: 0.3, "all of it is heard")
        XCTAssertEqual(heard.inside.count, 0, "it never stops inside a phrase")
        // Each sentence is 0.5 s late. The rest is room for a busy Mac.
        XCTAssertLessThan(heard.between.max() ?? 0, 0.7, "it goes on as soon as the next is there")
    }

    func testSpeechThatIsMadeFastStartsAtOnceAndNeverStops() async throws {
        let heard = try await play("sentences, 10x", (0..<3).flatMap { n in Self.phrase.map { (Double(n) * 0.2, $0) } })
        XCTAssertEqual(heard.inside.count + heard.between.count, 0)
        XCTAssertLessThan(heard.first, 0.5)
    }
}
