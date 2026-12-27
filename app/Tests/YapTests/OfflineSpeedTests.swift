import Foundation
import XCTest
@testable import Yap

final class OfflineSpeedTests: XCTestCase {
    private let rate = 24000.0

    private final class CannedWAV: URLProtocol {
        static var responseBody = Data()
        static var receivedPitch: Double?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let body = Self.bodyData(request),
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                Self.receivedPitch = json["pitch"] as? Double
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private static func bodyData(_ request: URLRequest) -> Data? {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer { buffer.deallocate() }
            var body = Data()
            while true {
                let count = stream.read(buffer, maxLength: 4096)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            return body
        }
    }

    private func tone(_ hz: Double, seconds: Double) -> [Float] {
        (0..<Int(seconds * rate)).map { Float(0.5 * sin(2 * .pi * hz * Double($0) / rate)) }
    }

    /// Frequency from zero crossings over the middle of the clip.
    private func pitch(_ s: [Float]) -> Double {
        let a = s.count / 4, b = s.count * 3 / 4
        var crossings = 0
        for i in a + 1..<b where (s[i - 1] < 0) != (s[i] < 0) { crossings += 1 }
        return Double(crossings) / 2 / (Double(b - a) / rate)
    }

    private func rms(_ s: ArraySlice<Float>) -> Double {
        sqrt(s.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, s.count)))
    }

    private func run(_ speed: Double, seconds: Double = 2) throws -> [Float] {
        let wav = OfflineSpeed.encode(tone(440, seconds: seconds), sampleRate: rate)
        let out = try OfflineSpeed.apply(speed: speed, toWAV: wav)
        return try OfflineSpeed.decode(out).0
    }

    func testSpeedScalesDurationAndKeepsPitch() throws {
        for speed in [1.5, 0.5] {
            let out = try run(speed)
            let expected = 2.0 * rate / speed
            XCTAssertEqual(Double(out.count), expected, accuracy: 0.02 * expected, "speed \(speed)")
            XCTAssertEqual(pitch(out), 440, accuracy: 15, "pitch at \(speed)")
            // Neither end is lost to the unit's latency.
            XCTAssertGreaterThan(rms(out.prefix(Int(0.05 * rate))), 0.15, "start at \(speed)")
            XCTAssertGreaterThan(rms(out.suffix(Int(0.05 * rate))), 0.15, "end at \(speed)")
        }
    }

    func testUnitSpeedIsUntouchedAndShortClipSurvives() throws {
        let wav = OfflineSpeed.encode(tone(440, seconds: 1), sampleRate: rate)
        XCTAssertEqual(try OfflineSpeed.apply(speed: 1.0, toWAV: wav), wav)
        let short = try run(1.5, seconds: 0.06)
        XCTAssertEqual(Double(short.count), 0.06 * rate / 1.5, accuracy: 0.03 * rate)
    }

    func testExportCarriesAndRendersPitch() async throws {
        CannedWAV.responseBody = OfflineSpeed.encode(tone(440, seconds: 1), sampleRate: rate)
        CannedWAV.receivedPitch = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CannedWAV.self]
        var client = BackendClient(session: URLSession(configuration: config))
        client.base = URL(string: "http://wav-export.test")!

        let raw = try await client.wav(text: "test", voice: "af_heart", speed: 1.0, pitch: 12)
        XCTAssertEqual(CannedWAV.receivedPitch, 12, "the backend needs pitch for level makeup")

        let rendered = try OfflineSpeed.apply(speed: 1.0, pitchCents: 1200, toWAV: raw)
        XCTAssertEqual(pitch(try OfflineSpeed.decode(rendered).0), 880, accuracy: 15,
                       "the exported WAV should carry the playback pitch shift")
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try OfflineSpeed.apply(speed: 1.5, toWAV: Data([1, 2, 3])))
    }
}
