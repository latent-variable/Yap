import XCTest
@testable import Yap

/// The same policy the player runs, with a clock of its own and no sound.
final class SpeechCushionTests: XCTestCase {
    /// `quiet` seconds of silence after `sound` seconds of sound.
    private func phrase(_ sound: Double, _ quiet: Double = 0.2) -> [Float] {
        [Float](repeating: 0.4, count: Int((sound * 24000).rounded())) + [Float](repeating: 0, count: Int((quiet * 24000).rounded()))
    }

    private struct Heard {
        var first: Double?
        var gaps: [(length: Double, inside: Bool)] = []
        var samples: [Float] = []
    }

    /// Plays what the cushion hands over, in steps of 10 ms, as the player does.
    private func play(_ pieces: [(at: Double, samples: [Float])]) -> Heard {
        var cushion = SpeechCushion()
        var heard = Heard(), queue: [Float] = [], next = 0, now = 0.0, dry: Double?, ended = false
        cushion.begin()
        while !ended || !queue.isEmpty {
            while next < pieces.count, pieces[next].at <= now {
                queue += cushion.feed(pieces[next].samples)
                next += 1
            }
            if next == pieces.count, !ended { queue += cushion.end(); ended = true }
            if !queue.isEmpty {
                if heard.first == nil { heard.first = now }
                if let since = dry { heard.gaps.append((now - since, abs(heard.samples.last!) > 0.01)) }
                dry = nil
                let n = min(queue.count, 240)
                heard.samples += queue[..<n]
                queue.removeFirst(n)
                if queue.isEmpty, !ended { cushion.ranDry(); dry = now + 0.01 }
            }
            now += 0.01
        }
        return heard
    }

    private func cut(_ x: [Float]) -> [[Float]] {
        stride(from: 0, to: x.count, by: 4800).map { Array(x[$0..<min(x.count, $0 + 4800)]) }
    }
    /// Each sentence at once, `every` seconds apart, as the backend sends them.
    private func sentences(_ n: Int, _ one: [Float], every: Double) -> [(at: Double, samples: [Float])] {
        (0..<n).flatMap { i in cut(one).map { (Double(i + 1) * every, $0) } }
    }

    /// As the backend sends it. Each sentence takes 2.5 s to make and 2 s to hear, so no
    /// pause can be shorter than 0.5 s, and none may be longer.
    func testBetweenSentencesItGoesOnAsSoonAsTheNextIsThere() {
        let all = sentences(10, phrase(1.8), every: 2.5)
        let heard = play(all)
        XCTAssertEqual(heard.first!, 2.5, accuracy: 0.011, "it starts with the first sentence, however slow")
        XCTAssertEqual(heard.samples, all.flatMap(\.samples), "every sample, in order")
        XCTAssertFalse(heard.gaps.contains(where: \.inside))
        XCTAssertEqual(heard.gaps.count, 9, "it did run dry")
        XCTAssertLessThan(heard.gaps.map(\.length).max()!, 0.53)
        XCTAssertLessThan(heard.gaps.map(\.length).reduce(0, +), 9 * 0.53)
    }

    /// The user can set the pauses between sentences very short.
    func testAShortPauseFromTheBackendStillEndsASentence() {
        let heard = play(sentences(6, phrase(1.9, 0.06), every: 2.5))
        XCTAssertFalse(heard.gaps.contains(where: \.inside))
        XCTAssertLessThan(heard.gaps.map(\.length).max()!, 0.58)
    }

    func testAfterBreakingOffInsideAPhraseItGathersMoreFirst() {
        var cushion = SpeechCushion()
        XCTAssertEqual(cushion.feed([Float](repeating: 0.4, count: 9600)).count, 9600)
        cushion.ranDry()
        XCTAssertEqual(cushion.feed(phrase(1.8)), [])
        XCTAssertEqual(cushion.feed(phrase(1.8)).count, 96000)
    }

    func testPiecesThatDripInStopOnlyBetweenPhrases() {
        let all = cut((0..<8).flatMap { _ in phrase(1.8) }).enumerated().map { (at: Double($0.offset) * 0.22, samples: $0.element) }
        let heard = play(all)
        XCTAssertEqual(heard.samples, all.flatMap(\.samples))
        XCTAssertGreaterThan(heard.gaps.count, 0)
        XCTAssertFalse(heard.gaps.contains(where: \.inside))
    }

    func testFastSpeechStartsWithTheFirstPiecesAndNeverStops() {
        let heard = play(sentences(8, phrase(1.8), every: 0.2))
        XCTAssertEqual(heard.first!, 0.2, accuracy: 0.011)
        XCTAssertEqual(heard.gaps.count, 0)
    }

    func testAShortClipIsPlayedWhenItEnds() {
        let clip = phrase(0.15, 0)
        XCTAssertEqual(play([(0.1, clip)]).samples, clip)
    }

    /// Or the stream waits for the player, and the player for the stream.
    func testSoundWithoutAnyPauseIsNotHeldForever() {
        var cushion = SpeechCushion()
        _ = cushion.feed(phrase(1))
        cushion.ranDry()
        var out = 0
        for _ in 0..<50 { out += cushion.feed([Float](repeating: 0.4, count: 4800)).count }
        XCTAssertGreaterThan(out, 0)
        XCTAssertLessThan(Double(cushion.heldSamples) / 24000, AudioPlayer.maxQueuedSeconds)
    }

    /// A word that closes for a moment ("lit·tle") is one word.
    func testAShortSilenceInsideAWordIsNoPlaceToStop() {
        var cushion = SpeechCushion()
        _ = cushion.feed(phrase(1))
        cushion.ranDry()
        let closed = [Float](repeating: 0.002, count: 2160)   // 0.09 s
        XCTAssertEqual(cushion.feed(phrase(3.5, 0) + closed + phrase(0.5, 0)), [])
    }
}
