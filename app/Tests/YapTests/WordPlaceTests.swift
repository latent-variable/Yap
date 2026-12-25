import XCTest
@testable import Yap

final class WordPlaceTests: XCTestCase {
    private func cut(_ sent: String, _ p: WordPlace?) -> String? {
        p.map { (sent as NSString).substring(with: NSRange(location: $0.from, length: $0.to - $0.from)) }
    }

    func testEveryWordIsFoundWhereItWasSent() {
        let sent = "## Done 🎉\n\nThe **gate** is open, see [the log](https://example.com/a/b).\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nIt is open."
        let spoken = "Done\n\nThe gate is open, see the log.\n\nIt is open."
        let places = WordMap.places(of: spoken, in: sent)
        XCTAssertEqual(places.map { cut(sent, $0) }, ["Done", "The", "gate", "is", "open", "see", "the", "log", "It", "is", "open"])
        XCTAssertEqual(places.last!!.from, (sent as NSString).range(of: "It is").location + 6)
        XCTAssertFalse(places.contains { $0!.rough })
    }

    func testARewrittenWordPointsAtWhatItWasAndSaysSo() {
        let sent = "Ask NATO to run getUserName now, then stop."
        let places = WordMap.places(of: "Ask naytoe to run get User Name now, then stop.", in: sent)
        XCTAssertEqual(places.map { cut(sent, $0) }, ["Ask", "NATO", "to", "run", "getUserName", "getUserName", "getUserName", "now", "then", "stop"])
        XCTAssertEqual(places.map { $0!.rough }, [false, true, false, false, true, true, true, false, false, false])
    }

    func testAWordThatWasNotSentHasNoPlace() {
        XCTAssertEqual(WordMap.places(of: "Open the main gate", in: "Open the gate").map { $0 == nil }, [false, false, true, false])
    }

    func testAHugeUnrelatedTextIsGivenUpOnQuickly() {
        let a = (0..<20000).map { "a\($0)" }.joined(separator: " "), b = (0..<20000).map { "b\($0)" }.joined(separator: " ")
        let t = Date()
        XCTAssertEqual(WordMap.places(of: a, in: b).count, 20000)
        XCTAssertLessThan(Date().timeIntervalSince(t), 5)
    }

    func testTheWordFollowsTheMarksAcrossSegmentsAndPauses() {
        let sent = "One two. *Three* four."
        let t = ReadTracker(sent: sent, cleaned: "One two. Three four.") { _, _ in nil }
        t.mark(SegmentMark(text: "One two.", samples: 24000, silence: 12000, times: [[0.1, 0.4], [0.5, 0.9]]))
        t.mark(SegmentMark(text: "Three four.", samples: 24000, silence: 0, times: [[0.2, 0.4], [0.6, 0.9]]))
        XCTAssertNil(t.word(at: 0.05))
        XCTAssertEqual([0.2, 0.7, 1.4, 1.75, 2.2].map { cut(sent, t.word(at: $0)!) }, ["One", "two", "two", "Three", "four"])
        XCTAssertFalse(t.word(at: 0.2)!!.rough)
    }

    func testCRLFInTheTextKeepsEveryWordPlaceAndTheDividerLine() {
        let sent = "a\r\nb\r\nc"
        let spoken = Preprocess.clean(sent, options: Preprocess.options(for: .general), custom: [])
        XCTAssertEqual(spoken, "a\nb\nc")
        XCTAssertEqual(WordMap.places(of: spoken, in: sent).map { cut(sent, $0) }, ["a", "b", "c"])
        XCTAssertEqual(WordMap.places(of: "a\r\nb\r\nc", in: sent).map { cut(sent, $0) }, ["a", "b", "c"], "the separator is two units, not one")
        let divider = Preprocess.clean("A\r\n────────\r\nB", options: Preprocess.options(for: .general), custom: [])
        XCTAssertEqual(divider, "A\nB", "a CR LF divider is isolated and dropped, as with LF")
    }

    func testAWordWhoseTimeIsNotSureIsNeverReported() async throws {
        let words = "One two three four five six"
        let t = ReadTracker(sent: words, cleaned: words) { _, _ in [0.1, nil, 0.5, nil, nil, 2.9] }
        t.mark(SegmentMark(text: words, samples: 72000, silence: 0, times: nil))
        t.audio(Data(count: 144_000))
        for _ in 0..<100 where t.starts.first?.sure == false { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(t.starts.map(\.sure), [true, true, true, false, false, true], "two sits between close neighbours; four and five could be anywhere in two seconds")
        XCTAssertNil(t.word(at: t.starts[3].start + 0.01)!)
        let k = ReadTracker(sent: "One two", cleaned: "One two") { _, _ in nil }
        k.mark(SegmentMark(text: "One two", samples: 24000, silence: 0, times: [[0.1, 0.4], nil]))
        XCTAssertEqual(k.starts.map(\.sure), [true, false])
    }

    func testAChangedWordDoesNotSendTheRestToALaterSentence() {
        let sent = "The gate is open. It was shut all day. The lamp is lit. A gale came. The fox ran."
        let t = ReadTracker(sent: sent, cleaned: sent) { _, _ in nil }
        t.mark(SegmentMark(text: "Fox gate is", samples: 24000, silence: 0, times: [[0.0, 0.2], [0.3, 0.5], [0.6, 0.9]]))
        XCTAssertEqual([0.1, 0.4, 0.7].map { cut(sent, t.word(at: $0)!) }, [nil, "gate", "is"])
        let far = ReadTracker(sent: sent, cleaned: sent) { _, _ in nil }
        far.mark(SegmentMark(text: "fox gate", samples: 24000, silence: 0, times: [[0.0, 0.2], [0.3, 0.5]]))
        XCTAssertEqual([0.1, 0.4].map { cut(sent, far.word(at: $0)!) }, [nil, "gate"], "the fox is five sentences on")
    }

    func testNothingIsReportedUntilTheEarHasHeardTheAudio() async throws {
        let t = ReadTracker(sent: "One two three", cleaned: "One two three") { samples, words in
            XCTAssertEqual([samples.count, words.count], [24000, 3])
            return [0.5, nil, 0.9]
        }
        t.mark(SegmentMark(text: "One two three", samples: 24000, silence: 0, times: nil))
        XCTAssertNil(t.word(at: 0.01)!)
        t.audio(Data(count: 30000))
        t.audio(Data(count: 18000))
        for _ in 0..<100 where t.starts.first?.sure == false { try await Task.sleep(nanoseconds: 10_000_000) }
        let s = t.starts
        XCTAssertEqual([s[0].start, s[2].start], [0.5, 0.9])
        XCTAssertTrue(s[1].start > 0.5 && s[1].start < 0.9, "\(s[1].start)")
        XCTAssertNil(t.word(at: 0.4))
        XCTAssertEqual(t.word(at: 0.95)!!.from, 8)
    }

    func testOnlyTheTimesOfTheEarAreUsed() {
        let heard = [("the", 0.1), ("harbor", 0.3), ("gate", 0.7), ("um", 0.9), ("is", 1.0), ("eleven", 1.2)].map { WordEar.Heard(text: $0.0, start: $0.1) }
        XCTAssertEqual(WordEar.match(["The", "harbour", "gate", "is", "11", "open."], heard), [0.1, 0.3, 0.7, 1.0, nil, nil])
    }
}
