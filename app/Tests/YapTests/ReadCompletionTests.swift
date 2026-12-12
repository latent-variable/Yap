import XCTest
@testable import Yap

final class ReadCompletionTests: XCTestCase {
    @MainActor
    func testReadFinishesAfterStatusChangesDuringDrain() async {
        let state = AppState.shared
        defer { state.stop() }

        state.status = .reading
        var queuedChecks = 0
        var finished = false

        await AppState.drainRead(
            generationIsCurrent: { true },
            audioHasQueued: {
                queuedChecks += 1
                if queuedChecks == 1 {
                    state.status = .error("Export failed")
                    return true
                }
                return false
            },
            onFinished: {
                finished = true
                state.status = .idle
            }
        )

        XCTAssertEqual(queuedChecks, 2, "the current read should wait for its audio to drain")
        XCTAssertTrue(finished, "a status message must not suppress read completion")
        XCTAssertEqual(state.status, .idle)
    }
}
