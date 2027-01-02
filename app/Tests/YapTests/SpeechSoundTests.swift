import AVFoundation
import XCTest
@testable import Yap

/// Speech that is sent back instead of played, with a made-up voice: every sentence is a
/// tone, and no engine, player or socket is used.
final class SpeechSoundTests: XCTestCase {
    private struct Said { var text: String; var seconds = 1.0; var silence = 0.5; var times: [[Double]?]? = nil }

    private static func tone(_ seconds: Double, hz: Double = 440) -> Data {
        (0..<Int(seconds * 24000)).map { Int16(12000 * sin(2 * .pi * hz * Double($0) / 24000)) }.withUnsafeBytes { Data($0) }
    }

    /// As `BackendClient.streamPCM` does it: a mark, its PCM in pieces, then the question.
    private static func voice(_ said: [Said], breaks: Bool = false) -> SpeechSound.Voice {
        { onMark, onChunk, goOn in
            for s in said {
                let silence = Int(s.silence * 24000), pcm = tone(s.seconds) + Data(count: silence * 2)
                onMark(SegmentMark(text: s.text, samples: Int(s.seconds * 24000), silence: silence, times: s.times))
                for at in stride(from: 0, to: pcm.count, by: 9600) { onChunk(pcm[at..<min(pcm.count, at + 9600)]) }
                guard await goOn() else { return }
            }
            if breaks { throw URLError(.networkConnectionLost) }
        }
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [[String: Any]] = []
        func add(_ data: Data) {
            XCTAssertEqual(data.last, UInt8(ascii: "\n"))
            XCTAssertEqual(data.filter { $0 == UInt8(ascii: "\n") }.count, 1, "one object, one line")
            let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            lock.lock(); got.append(o ?? [:]); lock.unlock()
        }
        var all: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return got }
        var sounds: [[String: Any]] { all.filter { $0["aac"] != nil } }
        var words: [[[String: Any]]] { all.compactMap { $0["words"] as? [[String: Any]] } }
    }

    @MainActor
    private func answer(_ text: String, cleaned: String? = nil, _ voice: @escaping SpeechSound.Voice, semitones: Double = 0,
                        ear: @escaping @Sendable ([Float], [String]) async -> [Double?]? = { _, _ in nil }) async -> Lines {
        let lines = Lines()
        _ = await SpeechSound.answer(sent: text, cleaned: cleaned ?? text, semitones: semitones, voice: voice, ear: ear,
                                     refusal: { nil }, write: { lines.add($0); return true })
        return lines
    }

    /// What a program that got the sound hears.
    private func decode(_ aac: Data) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appending(path: "yap-\(UUID().uuidString).aac")
        try aac.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, 24000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        var out: [Float] = []
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
        while file.framePosition < file.length {
            try file.read(into: buf)
            if buf.frameLength == 0 { break }
            out.append(contentsOf: UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
        }
        return out
    }

    private func sound(_ line: [String: Any]) -> Data { Data(base64Encoded: line["aac"] as? String ?? "") ?? Data() }

    /// Where the tone begins and ends, in seconds.
    private func loud(_ x: [Float]) -> (from: Double, to: Double) {
        let at = x.indices.filter { abs(x[$0]) > 0.1 }
        return (Double(at.first ?? 0) / 24000, Double(at.last ?? 0) / 24000)
    }

    private func hz(_ x: [Float]) -> Double {
        let mid = x[12000..<20000]
        return Double(zip(mid, mid.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count) / 2 / (8000.0 / 24000)
    }

    func testEachSentenceIsSoundThenItsWordsAndTheOutcomeIsLast() async throws {
        let text = "One **two**. Three four."
        let lines = await answer(text, cleaned: "One two. Three four.", Self.voice([
            Said(text: "One two.", times: [[0.1, 0.4], [0.5, 0.9]]),
            Said(text: "Three four.", silence: 0, times: [[0.2, 0.4], nil]),
        ]))
        XCTAssertEqual(lines.all.count, 5)
        XCTAssertNotNil(lines.all[0]["aac"])
        XCTAssertEqual(lines.all.last?["outcome"] as? String, "finished")
        XCTAssertEqual(lines.sounds.map { $0["sentence"] as? Int }, [0, 1])
        XCTAssertEqual(lines.all.filter { $0["words"] != nil }.map { $0["sentence"] as? Int }, [0, 1])
        func cut(_ w: [String: Any]) -> String {
            (text as NSString).substring(with: NSRange(location: w["from"] as! Int, length: (w["to"] as! Int) - (w["from"] as! Int)))
        }
        XCTAssertEqual(lines.words.map { $0.map(cut) }, [["One", "two"], ["Three"]], "a word whose time is not known is left out")
        // The tone begins at 0 of its sentence, so a word at 0.1 is 0.1 after it is heard.
        for (i, expected) in [0.1, 0.2].enumerated() {
            let heard = loud(try decode(sound(lines.sounds[i]))).from
            XCTAssertEqual((lines.words[i][0]["at"] as! Double) - heard, expected, accuracy: 0.015)
        }
    }

    func testTheSoundIsWholeSmallAndAsLongAsItSays() async throws {
        let lines = await answer("One. Two.", Self.voice([Said(text: "One."), Said(text: "Two.", silence: 0)]))
        let parts = lines.sounds.map(sound)
        for (i, part) in parts.enumerated() {
            let heard = try decode(part)
            XCTAssertEqual(Double(heard.count) / 24000, lines.sounds[i]["seconds"] as! Double, accuracy: 0.001)
            XCTAssertEqual(loud(heard).to - loud(heard).from, 1, accuracy: 0.02, "no end of it is lost")
            XCTAssertEqual(hz(heard), 440, accuracy: 10)
            XCTAssertLessThan(part.count, 9000, "about 32 kbit/s")
        }
        // Put one after another they are one sound, with the pause a read has.
        let both = try decode(parts[0] + parts[1])
        let quiet = both.indices.filter { abs(both[$0]) > 0.1 }
        let pause = zip(quiet, quiet.dropFirst()).map { $1 - $0 }.max() ?? 0
        XCTAssertEqual(Double(pause) / 24000, 0.5, accuracy: 0.03)
    }

    func testAPitchIsInTheSound() async throws {
        let lines = await answer("One.", Self.voice([Said(text: "One.")]), semitones: -5)
        XCTAssertEqual(hz(try decode(sound(lines.sounds[0]))), 440 * pow(2, -5.0 / 12), accuracy: 12)
    }

    func testWhenTheEngineHasNoTimesTheWordsAreHeardBack() async {
        let lines = await answer("One two.", Self.voice([Said(text: "One two.")]), ear: { samples, words in
            XCTAssertEqual(samples.count, 24000, "the sentence, without the pause after it")
            XCTAssertEqual(words, ["One", "two."])
            try? await Task.sleep(nanoseconds: 50_000_000)
            return [0.2, 0.6]
        })
        XCTAssertEqual(lines.words.map(\.count), [2])
        XCTAssertEqual((lines.words[0][1]["at"] as! Double) - (lines.words[0][0]["at"] as! Double), 0.4, accuracy: 0.002)
        let deaf = await answer("One two.", Self.voice([Said(text: "One two.")]))
        XCTAssertEqual(deaf.words.map(\.count), [0], "no guess is passed on as a time")
        XCTAssertEqual(deaf.all.last?["outcome"] as? String, "finished")
    }

    /// The model that hears the words back can take many seconds to load the first time.
    func testTheSoundNeverWaitsForTheWords() async {
        let lines = Lines()
        let text = "One. Two. Three."
        _ = await SpeechSound.answer(sent: text, cleaned: text, semitones: 0,
                                     voice: Self.voice([Said(text: "One."), Said(text: "Two."), Said(text: "Three.")]), ear: { _, _ in
            while lines.sounds.count < 3 { do { try await Task.sleep(nanoseconds: 5_000_000) } catch { return nil } }
            return [0.1]
        }, refusal: { nil }, write: { lines.add($0); return true })
        XCTAssertEqual(lines.all.prefix(3).compactMap { $0["aac"] }.count, 3)
        XCTAssertEqual(lines.words.map(\.count), [1, 1, 1], "and the end waits for them")
        XCTAssertEqual(lines.all.last?["outcome"] as? String, "finished")
    }

    func testABrokenOrEmptyStreamIsNeverFinished() async {
        let broken = await answer("One. Two.", Self.voice([Said(text: "One.")], breaks: true))
        XCTAssertEqual(broken.sounds.count, 1, "what was made was sent")
        XCTAssertEqual(broken.all.last?["outcome"] as? String, "error")
        XCTAssertNotNil(broken.all.last?["error"])
        let empty = await answer("One.", { _, onChunk, goOn in onChunk(Data(count: 9600)); _ = await goOn() })
        XCTAssertEqual(empty.all.map { $0["outcome"] as? String }, ["error"])
    }

    // MARK: in the app

    /// A voice that says one sentence and then goes on until it is cancelled.
    private static func endless(_ ended: XCTestExpectation) -> SpeechSound.Voice {
        { onMark, onChunk, goOn in
            // With its times, so that no speech model is loaded to hear it back.
            try await voice([Said(text: "One.", times: [[0.1, 0.5]])])(onMark, onChunk, goOn)
            do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { ended.fulfill(); throw error }
        }
    }

    private static let text = "One two three, for nobody else."

    @MainActor
    private func begin(_ voice: @escaping SpeechSound.Voice, ears: @escaping @MainActor () -> Dictation.State = { .idle },
                       until ready: (Lines) -> Bool = { !$0.sounds.isEmpty }) async throws -> (Lines, Task<Void, Never>) {
        let state = AppState.shared, lines = Lines()
        let asked = try state.soundRequest(Self.text, options: .init(clean: false)).get()
        let run = Task { await state.synthesize(asked, dictation: ears, voice: voice) { lines.add($0); return true } }
        while !ready(lines) { try await Task.sleep(nanoseconds: 5_000_000) }
        return (lines, run)
    }

    @MainActor
    func testItTouchesNothingOfThePersonsOwn() async throws {
        let state = AppState.shared, prefs = Prefs.shared
        state.stop()
        // Never the History file of whoever runs this.
        HistoryStore.probeFileURL = FileManager.default.temporaryDirectory.appending(path: "yap-history-\(UUID().uuidString).json")
        let before = (state.lastCaptured, state.lastCleaned, state.currentVoiceId, prefs.speed, prefs.pitch, HistoryStore.shared.spoken.count)
        let ended = expectation(description: "cancelled")
        let (lines, run) = try await begin(Self.endless(ended))
        XCTAssertEqual(state.status, .idle, "nothing is being read")
        XCTAssertFalse(state.audio.hasQueued)
        state.stop()
        await run.value
        await fulfillment(of: [ended], timeout: 10)
        XCTAssertEqual(lines.all.last?["reason"] as? String, "speaking")
        let after = (state.lastCaptured, state.lastCleaned, state.currentVoiceId, prefs.speed, prefs.pitch, HistoryStore.shared.spoken.count)
        XCTAssertTrue(before == after)
    }

    @MainActor
    func testAReadAtTheMacEndsItAtOnce() async throws {
        let state = AppState.shared
        state.stop()
        defer { state.stop() }
        let ended = expectation(description: "cancelled")
        let (lines, run) = try await begin(Self.endless(ended))
        _ = try state.speak("A read.", options: .init(clean: false), interrupt: true).get()
        state.stop()   // before its stream can begin: no engine and no sound in a test
        await run.value
        await fulfillment(of: [ended], timeout: 10)
        XCTAssertEqual(lines.all.last?["outcome"] as? String, "stopped")
        XCTAssertEqual(lines.all.last?["reason"] as? String, "speaking")
    }

    @MainActor
    func testADictationEndsItAndAnOldErrorOfOneDoesNot() async throws {
        AppState.shared.stop()
        var ears = Dictation.State.error("the microphone was away")
        let ended = expectation(description: "cancelled")
        let (lines, run) = try await begin(Self.endless(ended), ears: { ears })
        ears = .listening
        await run.value
        await fulfillment(of: [ended], timeout: 10)
        XCTAssertEqual(lines.all.last?["reason"] as? String, "dictating")
        // While one is on it does not begin at all.
        let (none, over) = try await begin({ _, _, _ in XCTFail("it was asked to speak") }, ears: { .listening }, until: { !$0.all.isEmpty })
        await over.value
        XCTAssertEqual(none.all.map { $0["reason"] as? String }, ["dictating"])
    }

    @MainActor
    func testANewerOneReplacesItAndNothingIsMadeAheadMeanwhile() async throws {
        let state = AppState.shared
        state.stop()
        let first = expectation(description: "the first"), second = expectation(description: "the second")
        let (old, oldRun) = try await begin(Self.endless(first))
        let (new, newRun) = try await begin(Self.endless(second))
        await oldRun.value
        XCTAssertEqual(old.all.last?["reason"] as? String, "replaced")
        guard case .success(let (stopped, _)) = await state.prepare("Later.", options: .init(clean: false), dictation: { .idle }) else { return XCTFail("refused as an error") }
        XCTAssertEqual(stopped, "speaking")
        newRun.cancel()
        await newRun.value
        XCTAssertEqual(new.all.last?["reason"] as? String, "gone")
        await fulfillment(of: [first, second], timeout: 10)
    }

    /// What is stopped while a line is on its way: the outcome waits for it.
    @MainActor
    func testTheOutcomeNeverOvertakesALine() async {
        let lines = Lines()
        var stop = false
        _ = await SpeechSound.answer(sent: "One.", cleaned: "One.", semitones: 0, voice: Self.voice([Said(text: "One.")]), ear: { _, _ in nil },
                                     refusal: { stop ? "speaking" : nil }, write: { data in
            await MainActor.run { stop = true }
            if data.count > 200 { await Task.detached { try? await Task.sleep(nanoseconds: 400_000_000) }.value }
            lines.add(data)
            return true
        })
        XCTAssertEqual(lines.all.count, 2)
        XCTAssertNotNil(lines.all.first?["aac"])
        XCTAssertEqual(lines.all.last?["reason"] as? String, "speaking")
    }

    func testTheRequestTakesOnlyWhatDecidesTheSound() {
        XCTAssertEqual(try? AgentAPI.route(method: "POST", path: "/synthesize").get(), .synthesize)
        XCTAssertNotEqual(try? AgentAPI.route(method: "GET", path: "/synthesize").get(), .synthesize)
    }
}
