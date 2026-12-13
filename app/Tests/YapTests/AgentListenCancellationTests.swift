import XCTest
@testable import Yap

final class AgentListenCancellationTests: XCTestCase {
    @MainActor
    func testCancelledListenReleasesSessionWhileModelLoadContinues() async {
        let controller = DictationController()
        let prefs = Prefs.shared
        let wasEnabled = prefs.dictationEnabled
        defer {
            prefs.dictationEnabled = wasEnabled
            controller.simulatedModelLoad = nil
        }
        prefs.dictationEnabled = true
        controller.headless = true

        let loadStarted = expectation(description: "independent model load started")
        var finishLoad: (() -> Void)?
        controller.simulatedModelLoad = {
            let loadTask = Task {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    finishLoad = { continuation.resume() }
                    loadStarted.fulfill()
                }
            }
            await loadTask.value
        }

        let listen = Task {
            await controller.listenForAgent(maxSeconds: 10, silenceSeconds: 1, insert: false)
        }
        await fulfillment(of: [loadStarted], timeout: 1)
        XCTAssertNotNil(controller.agentSession)

        listen.cancel()
        for _ in 0..<50 where controller.agentSession != nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertNil(controller.agentSession, "cancellation must release the session before model loading finishes")
        XCTAssertNotNil(finishLoad, "the independent model load should still be running")

        finishLoad?()
        _ = await listen.value
    }
}
