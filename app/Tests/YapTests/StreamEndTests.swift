import XCTest
@testable import Yap

/// A read that breaks off must fail, never pass for a finished one, whether or not its
/// caller follows the words.
final class StreamEndTests: XCTestCase {
    private static let footer = Data("YEND".utf8)

    /// Answers every request of its session with one prepared stream.
    private final class Canned: URLProtocol {
        nonisolated(unsafe) static var body = Data()
        nonisolated(unsafe) static var headers: [String: String] = [:]
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: Self.headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func stretch(_ text: String, samples: Int, silence: Int) -> Data {
        let mark = Data(#"{"text":"\#(text)","samples":\#(samples),"silence":\#(silence),"times":null}"#.utf8)
        var out = Data("M".utf8)
        withUnsafeBytes(of: UInt32(mark.count).littleEndian) { out.append(contentsOf: $0) }
        return out + mark + Data(repeating: 7, count: (samples + silence) * 2)
    }

    /// The marks and the audio bytes that came out, and whether it said it was incomplete.
    private func read(_ body: Data, marked: Bool = true) async throws -> (marks: [String], audio: Int, incomplete: Bool) {
        Canned.body = body
        Canned.headers = ["X-Stream-Footer": "YEND"].merging(marked ? ["X-Marks": "1"] : [:]) { a, _ in a }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Canned.self]
        var marks: [String] = [], audio = 0
        do {
            try await BackendClient(session: URLSession(configuration: config))
                .streamPCM(text: "x", voice: "v", speed: 1, onMark: marked ? { marks.append($0.text) } : nil) { audio += $0.count }
        } catch let e as NSError where e.localizedDescription.contains("incomplete") {
            return (marks, audio, true)
        }
        return (marks, audio, false)
    }

    func testAPreparationThatFailedIsNotAFinishedOne() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Canned.self]
        let client = BackendClient(session: URLSession(configuration: config))
        let made = SpeechAhead.Counter()
        Canned.headers = [:]
        Canned.body = Data("1.50\n2.00\n".utf8)
        try await client.prepare(text: "x", voice: "v", engine: "kokoro", pitch: 0, onSentence: made.add)
        XCTAssertEqual(made.made, .init(sentences: 2, seconds: 3.5))
        Canned.body = Data("1.50\nfailed\n".utf8)
        do {
            try await client.prepare(text: "x", voice: "v", engine: "kokoro", pitch: 0, onSentence: made.add)
            XCTFail("it passed for a finished one")
        } catch {}
        XCTAssertEqual(made.made.sentences, 3, "what came before it counts")
    }

    func testAWholeMarkedStreamIsFinishedAndPlaysNothingButItsAudio() async throws {
        let r = try await read(stretch("One.", samples: 9000, silence: 500) + stretch("Two.", samples: 100, silence: 0) + Self.footer)
        XCTAssertEqual(r.marks, ["One.", "Two."])
        XCTAssertEqual(r.audio, 9600 * 2)
        XCTAssertFalse(r.incomplete)
    }

    func testAMarkedStreamWithoutItsFooterIsIncomplete() async throws {
        let r = try await read(stretch("One.", samples: 9000, silence: 500))
        XCTAssertTrue(r.incomplete)
        XCTAssertEqual(r.audio, 9500 * 2, "what came before is still heard")
    }

    func testAMarkedStreamThatEndsInsideAStretchIsIncomplete() async throws {
        let whole = stretch("One.", samples: 9000, silence: 500)
        for lost in [2, 5000, 9400, 19000] {
            let r = try await read(whole.dropLast(lost))
            XCTAssertTrue(r.incomplete, "\(lost) bytes short")
        }
        // Sound that happens to read like the footer does not end a stretch.
        let r = try await read(whole.dropLast(5000) + Self.footer)
        XCTAssertTrue(r.incomplete)
    }

    /// `/synthesize` over the real client: each sentence is sent, and a stream that breaks
    /// off is an error.
    @MainActor
    func testSpeechSentBackFollowsTheStreamToItsEnd() async {
        final class Out: @unchecked Sendable { var lines: [String] = [] }
        func outcome(_ body: Data) async -> (sounds: Int, last: String) {
            Canned.body = body
            Canned.headers = ["X-Stream-Footer": "YEND", "X-Marks": "1"]
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Canned.self]
            let client = BackendClient(session: URLSession(configuration: config)), out = Out()
            _ = await SpeechSound.answer(sent: "One. Two.", cleaned: "One. Two.", semitones: 0, voice: { onMark, onChunk, goOn in
                try await client.streamPCM(text: "x", voice: "v", speed: 1, awaitCapacity: goOn, onMark: onMark, onChunk: onChunk)
            }, ear: { _, _ in nil }, refusal: { nil }, write: { out.lines.append(String(decoding: $0, as: UTF8.self)); return true })
            return (out.lines.filter { $0.contains(#""aac""#) }.count, out.lines.last ?? "")
        }
        let two = stretch("One.", samples: 9000, silence: 500) + stretch("Two.", samples: 100, silence: 0)
        let whole = await outcome(two + Self.footer), broken = await outcome(two)
        XCTAssertEqual(whole.sounds, 2)
        XCTAssertEqual(whole.last, "{\"outcome\":\"finished\"}\n")
        XCTAssertEqual(broken.sounds, 2)
        XCTAssertTrue(broken.last.contains(#""outcome":"error""#), broken.last)
    }

    func testAnUnmarkedStreamEndsAsItAlwaysDid() async throws {
        let audio = Data(repeating: 7, count: 30000)
        let whole = try await read(audio + Self.footer, marked: false), broken = try await read(audio, marked: false)
        XCTAssertEqual([whole.audio, whole.incomplete ? 1 : 0], [30000, 0])
        XCTAssertTrue(broken.incomplete)
    }
}
