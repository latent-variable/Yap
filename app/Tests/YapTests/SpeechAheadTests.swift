import XCTest
@testable import Yap

final class SpeechAheadTests: XCTestCase {
    private let free = SpeechAhead.Now(voice: .idle, waiting: 0, dictation: .idle, backendReady: true, changingModels: false, pressure: 1)

    func testOnlyWhileNothingElseHappensAndMemoryIsNormal() {
        func why(_ change: (inout SpeechAhead.Now) -> Void) -> String? { var n = free; change(&n); return SpeechAhead.refusal(n) }
        XCTAssertNil(SpeechAhead.refusal(free))
        for voice in [Status.reading, .paused, .loadingModel, .capturing] { XCTAssertEqual(why { $0.voice = voice }, "speaking") }
        XCTAssertNil(why { $0.voice = .error("x") })
        XCTAssertEqual(why { $0.waiting = 1 }, "speaking")
        for ears in [Dictation.State.loadingModel, .listening, .finishing, .transcribing, .error("x")] { XCTAssertEqual(why { $0.dictation = ears }, "dictating") }
        XCTAssertEqual(why { $0.backendReady = false }, "not_ready")
        XCTAssertEqual(why { $0.changingModels = true }, "not_ready")
        for pressure in [Int32(2), 4, 0, nil] { XCTAssertEqual(why { $0.pressure = pressure }, "memory", "unknown is not normal") }
        XCTAssertNotNil(SpeechAhead.memoryPressure())
    }

    @MainActor
    func testItStopsWhenSomethingElseBegins() async throws {
        var asked = 0
        let ended = expectation(description: "the work was cancelled")
        let why = try await SpeechAhead.run(refusal: { asked += 1; return asked > 2 ? "dictating" : nil }, make: {
            do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { ended.fulfill(); throw error }
        })
        XCTAssertEqual(why, "dictating")
        await fulfillment(of: [ended], timeout: 10)
    }

    @MainActor
    func testAReadCancelsItAndItsCallerIsTold() async throws {
        var work: Task<Void, Error>?
        let run = Task { try await SpeechAhead.run(refusal: { nil }, make: { try await Task.sleep(nanoseconds: 20_000_000_000) }, started: { work = $0 }) }
        while work == nil { await Task.yield() }
        work?.cancel()
        let why = try await run.value
        XCTAssertEqual(why, "speaking")
    }

    /// As `AppState.prepare` does it: cancel the one there is, then begin the newer.
    @MainActor
    func testANewerOneReplacesItAndItsCallerIsTold() async throws {
        var current: Task<Void, Error>?
        // The stream ends either way when it is cancelled: with an error, or as if done.
        for failing in [true, false] {
            let first = Task {
                try await SpeechAhead.run(refusal: { nil }, make: {
                    do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { if failing { throw error } }
                }, started: { current = $0 }, replaced: { current != $0 })
            }
            let before = current
            while current == before { await Task.yield() }
            current?.cancel()
            let second = try await SpeechAhead.run(refusal: { nil }, make: {}, started: { current = $0 }, replaced: { current != $0 })
            XCTAssertNil(second)
            let why = try await first.value
            XCTAssertEqual(why, "replaced")
        }
    }

    @MainActor
    func testACallerThatGoesAwayEndsIt() async throws {
        let run = Task { try await SpeechAhead.run(refusal: { nil }, make: { try await Task.sleep(nanoseconds: 20_000_000_000) }) }
        try await Task.sleep(nanoseconds: 50_000_000)
        run.cancel()
        let why = try await run.value
        XCTAssertEqual(why, "gone")
    }

    @MainActor
    func testDoneIsDoneAndAFailureIsAFailure() async throws {
        let why = try await SpeechAhead.run(refusal: { nil }, make: {})
        XCTAssertNil(why)
        do {
            _ = try await SpeechAhead.run(refusal: { nil }, make: { throw URLError(.badServerResponse) })
            XCTFail("a failure must not pass for done")
        } catch { XCTAssertTrue(error is URLError) }
    }

    func testTheRequestTakesOnlyWhatDecidesTheSound() {
        func code(_ json: String) -> String? {
            if case .failure(let e) = AgentAPI.parsePrepare(Data(json.utf8)) { return e.code }
            return nil
        }
        XCTAssertNil(code(#"{"text":"hi","voice":"kokoro:am_puck","pitch":-1,"clean":false}"#))
        XCTAssertEqual(code("{}"), "missing_field")
        for field in ["speed", "wait", "words", "interrupt", "effect"] { XCTAssertEqual(code(#"{"text":"hi","\#(field)":1}"#), "unknown_field") }
        XCTAssertEqual(try? AgentAPI.route(method: "POST", path: "/prepare").get(), .prepare)
    }
}

/// How long until the first sound, and how much silence the voice adds, with a real
/// sidecar and the real player, muted. Only on purpose:
///
///     YAP_MEASURE_PORT=18790 swift test --disable-keychain --filter SpeechAheadMeasure
final class SpeechAheadMeasure: XCTestCase {
    /// Every sentence has the number in it: one that was made for an earlier turn would be
    /// found, and the read "before" would not be one.
    private static func text(_ n: Int) -> String {
        """
        Build \(n) is done. Two of its \(n) tests were slow, so I ran them again. \
        Nothing changed in the \(n) parts that you use every day. \
        It is ready when you are, and it takes about \(n) minutes to install. \
        I would start with number \(n), the short one. Then we look at the other \(n) together.
        """
    }

    private struct Heard { var first = 0.0, gaps: [Double] = [] }

    private func read(_ client: BackendClient, _ text: String, _ engine: String, _ voice: String, rate: Float) async throws -> Heard {
        let player = AudioPlayer()
        player.overhear { _, _ in }   // mutes it
        let asked = ProcessInfo.processInfo.systemUptime
        try player.start(volume: 1, pitchCents: 0, rate: rate)
        let stream = Task {
            try await client.streamPCM(text: text, voice: voice, speed: 1, engine: engine, onMark: { _ in }) { player.feed($0) }
            player.flush()
        }
        let done = Task { _ = await stream.result; return ProcessInfo.processInfo.systemUptime }
        var heard = Heard(), dry: Double?, over = false
        Task { _ = await done.value; over = true }
        while !over || player.hasQueued {
            let now = ProcessInfo.processInfo.systemUptime
            if heard.first == 0 { if player.heardSeconds > 0 { heard.first = now - asked } }
            else if player.hasQueued { if let since = dry { heard.gaps.append(now - since); dry = nil } }
            else if dry == nil { dry = now }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await stream.value
        player.stop()
        return heard
    }

    func testMeasure() async throws {
        guard let port = ProcessInfo.processInfo.environment["YAP_MEASURE_PORT"] else { throw XCTSkip("needs a sidecar: YAP_MEASURE_PORT") }
        var client = BackendClient()
        client.base = URL(string: "http://127.0.0.1:\(port)")!
        func told(_ name: String, _ h: Heard) {
            var load = [0.0]; getloadavg(&load, 1)
            print(String(format: "AHEAD %@ (load %.0f): first sound %.2f s, %d gaps, %.2f s in all, longest %.2f", name, load[0], h.first,
                         h.gaps.count, h.gaps.reduce(0, +), h.gaps.max() ?? 0))
        }
        for (engine, voice) in [("kokoro", "af_alloy"), ("pocket", "michael")] {
            _ = try await read(client, "Ready.", engine, voice, rate: 1)   // loads it
            for turn in 0..<5 {
                told("\(voice) before", try await read(client, Self.text(20 + turn), engine, voice, rate: 1.5))
                let text = Self.text(30 + turn)
                let made = SpeechAhead.Counter(), began = ProcessInfo.processInfo.systemUptime
                try await client.prepare(text: text, voice: voice, engine: engine, pitch: 0, onSentence: made.add)
                print(String(format: "AHEAD %@ made %.1f s of speech in %.1f s", voice, made.made.seconds, ProcessInfo.processInfo.systemUptime - began))
                told("\(voice) after", try await read(client, text, engine, voice, rate: 1.5))
                // He presses for one while another is being made.
                let other = Task { try await client.prepare(text: Self.text(40 + turn), voice: voice, engine: engine, pitch: 0) { _ in } }
                try await Task.sleep(nanoseconds: 300_000_000)
                told("\(voice) during another", try await read(client, Self.text(50 + turn), engine, voice, rate: 1.5))
                other.cancel()
            }
        }
    }
}
