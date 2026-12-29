import AppKit
import XCTest
@testable import Yap

/// An app's copy arrives in two steps, a cleared clipboard and then the text, and a
/// read must take the text. On a pasteboard of its own, never the user's.
@MainActor
final class CopyLandsTests: XCTestCase {
    private var pb: NSPasteboard!

    override func setUp() async throws {
        pb = NSPasteboard.withUniqueName()
        pb.clearContents()
        pb.setString("the text from last time", forType: .string)
    }

    override func tearDown() async throws { pb.releaseGlobally() }

    private func copy(clearedAfter clear: Double, writtenAfter write: Double) {
        let pb = pb!
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(clear))
            pb.clearContents()
            try? await Task.sleep(for: .seconds(write - clear))
            pb.setString("the new highlight", forType: .string)
        }
    }

    func testWaitsForTheTextAfterTheClipboardWasCleared() async {
        let before = pb.changeCount
        copy(clearedAfter: 0.05, writtenAfter: 0.35)   // the text comes after the 0.2 s to begin
        let landed = await TextCapture.copyLands(on: pb, after: before, within: 0.2)
        XCTAssertTrue(landed)
        XCTAssertEqual(pb.string(forType: .string), "the new highlight")
    }

    func testACopyThatBeganBeforeThePressIsWaitedFor() async {
        pb.clearContents()
        copy(clearedAfter: 0, writtenAfter: 0.15)
        let landed = await TextCapture.copyLands(on: pb, after: pb.changeCount - 1, within: 0)
        XCTAssertTrue(landed)
        XCTAssertEqual(pb.string(forType: .string), "the new highlight")
    }

    func testNoCopyIsNotTakenForOne() async {
        let landed = await TextCapture.copyLands(on: pb, after: pb.changeCount, within: 0.1)
        XCTAssertFalse(landed)
    }

    func testAnEmptyCopyGivesUp() async {
        let before = pb.changeCount
        pb.clearContents()
        let landed = await TextCapture.copyLands(on: pb, after: before, within: 0.1, textWithin: 0.2)
        XCTAssertFalse(landed)
    }

    // After a press refused as a repeat.

    private func late(after count: Int? = nil, live: @MainActor () -> Bool = { true }) async -> String? {
        await TextCapture.lateCopy(on: pb, after: count ?? pb.changeCount, within: 0.6, live: live) { $0 == "the text from last time" }
    }

    func testTheNewTextIsReadWhenItArrivesAfterTheRefusal() async {
        copy(clearedAfter: 0.2, writtenAfter: 0.3)
        let text = await late()
        XCTAssertEqual(text, "the new highlight")
    }

    func testACopyLandingBeforeTheWaitStartsIsRead() async {
        let seen = pb.changeCount
        pb.clearContents(); pb.setString("the new highlight", forType: .string)
        let text = await late(after: seen)
        XCTAssertEqual(text, "the new highlight")
    }

    /// The refused text can be a selection, with something else on the clipboard.
    func testWhatWasOnTheClipboardAlreadyIsNotRead() async {
        pb.clearContents(); pb.setString("copied an hour ago", forType: .string)
        let text = await late()
        XCTAssertNil(text)
    }

    func testTheOldTextCopiedAgainIsNotTheNewOne() async {
        let pb = pb!
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            pb.clearContents(); pb.setString("the text from last time", forType: .string)
        }
        let again = await late()
        XCTAssertNil(again)
    }

    func testANewerPressEndsTheWait() async {
        copy(clearedAfter: 0.1, writtenAfter: 0.1)
        let text = await late(live: { false })
        XCTAssertNil(text)
    }

    func testDictatedTextIsNotReadAloud() async {
        let pb = pb!
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            pb.clearContents(); pb.setString("dictated words", forType: .string)
            TextCapture.noteOwnClipboardWrite(wasFresh: true)
        }
        let text = await late()
        XCTAssertNil(text)
    }
}
