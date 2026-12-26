import Foundation
import XCTest
@testable import Yap

@MainActor
final class PocketRefreshTests: XCTestCase {
    private final class Canned: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let body: Data
            switch request.url?.path {
            case "/engines":
                body = Data(#"{"kokoro":{"installed":true,"loaded":true},"pocket":{"installed":true,"loaded":false}}"#.utf8)
            case "/voices":
                body = Data(#"{"voices":[{"id":"eve","lang":"en","lang_label":"English","gender":"f"}]}"#.utf8)
            default:
                XCTFail("unexpected backend request: \(request.url?.path ?? "missing path")")
                body = Data()
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testAwaitedRefreshPublishesPocketInstalledBeforeReturning() async {
        let state = AppState.shared
        let oldInstalled = state.hdInstalled
        let oldVoices = state.hdVoices
        let oldVoice = state.prefs.hdVoice
        let oldEngine = state.prefs.engine
        let oldAutoLoad = state.prefs.autoLoadHD
        defer {
            state.hdInstalled = oldInstalled
            state.hdVoices = oldVoices
            state.prefs.hdVoice = oldVoice
            state.prefs.engine = oldEngine
            state.prefs.autoLoadHD = oldAutoLoad
        }
        state.hdInstalled = false
        state.prefs.hdVoice = "eve"
        state.prefs.engine = "kokoro"
        state.prefs.autoLoadHD = false

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Canned.self]
        var client = BackendClient(session: URLSession(configuration: config))
        client.base = URL(string: "http://pocket-refresh.test")!

        await state.refreshHDAsync(using: client)

        XCTAssertTrue(state.hdInstalled, "the awaited refresh must apply the backend's installed verdict before returning")
        XCTAssertEqual(state.hdVoices.map(\.id), ["eve"])
    }
}
