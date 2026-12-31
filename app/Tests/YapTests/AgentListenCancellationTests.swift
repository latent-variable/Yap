import XCTest
@testable import Yap

final class AgentListenCancellationTests: XCTestCase {
    @MainActor
    func testStoppingListenDuringModelLoadReturnsBeforeLoadFinishes() async {
        let controller = DictationController()
        let prefs = Prefs.shared
        let wasEnabled = prefs.dictationEnabled
        defer {
            prefs.dictationEnabled = wasEnabled
            controller.simulatedModelLoad = nil
        }
        prefs.dictationEnabled = true
        controller.headless = true

        let loadStarted = expectation(description: "model loading started")
        let listenReturned = expectation(description: "stopped listen returned")
        var finishLoad: (() -> Void)?
        controller.simulatedModelLoad = {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                finishLoad = { continuation.resume(returning: true) }
                loadStarted.fulfill()
            }
        }

        let listen = Task {
            let result = await controller.listenForAgent(maxSeconds: 10, silenceSeconds: 1, insert: false)
            listenReturned.fulfill()
            return result
        }
        await fulfillment(of: [loadStarted], timeout: 10)

        XCTAssertTrue(controller.stopAgentListen())
        XCTAssertNil(controller.agentSession, "stop must release the active listen while model loading continues")
        await fulfillment(of: [listenReturned], timeout: 10)

        finishLoad?()
        guard case .success(let stopped) = await listen.value else {
            XCTFail("a stopped listen should return successfully")
            return
        }
        XCTAssertEqual(stopped.reason, "stopped")
    }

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
            let loadTask = Task<Bool, Never> {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    finishLoad = { continuation.resume(returning: true) }
                    loadStarted.fulfill()
                }
            }
            return await loadTask.value
        }

        let listen = Task {
            await controller.listenForAgent(maxSeconds: 10, silenceSeconds: 1, insert: false)
        }
        await fulfillment(of: [loadStarted], timeout: 10)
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

    @MainActor
    func testRevokingAgentListenDuringModelLoadDoesNotStartCapture() async {
        let controller = DictationController()
        let prefs = Prefs.shared
        let wasDictationEnabled = prefs.dictationEnabled
        let wasAgentListenEnabled = prefs.agentListenEnabled
        let oldStartTimeout = DictationController.startTimeout
        defer {
            prefs.dictationEnabled = wasDictationEnabled
            prefs.agentListenEnabled = wasAgentListenEnabled
            DictationController.startTimeout = oldStartTimeout
            controller.simulatedModelLoad = nil
            controller.simulatedCapture = nil
        }
        prefs.dictationEnabled = true
        prefs.agentListenEnabled = true
        controller.headless = true
        DictationController.startTimeout = 0.1

        let loadStarted = expectation(description: "model loading started")
        var finishLoad: (() -> Void)?
        controller.simulatedModelLoad = {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                finishLoad = { continuation.resume(returning: true) }
                loadStarted.fulfill()
            }
        }
        var captureStarted = false
        controller.simulatedCapture = { _ in captureStarted = true }

        let listen = Task {
            await controller.listenForAgent(maxSeconds: 10, silenceSeconds: 1, insert: false)
        }
        await fulfillment(of: [loadStarted], timeout: 10)
        prefs.agentListenEnabled = false
        finishLoad?()

        let result = await listen.value
        guard case .success(let stopped) = result else {
            XCTFail("revoking listening during model loading should stop the request")
            return
        }
        XCTAssertEqual(stopped.reason, "stopped")
        XCTAssertFalse(captureStarted, "revoked startup must not call into microphone capture")
        XCTAssertNil(controller.agentSession)
    }
}
