import AVFoundation
import XCTest
@testable import Yap

/// The chain a request's `pitch` and `effect` go through, rendered offline.
final class VoiceChainTests: XCTestCase {
    private let rate = 24000.0

    /// Speech enough for a level: a 120 Hz buzz falling off with frequency, in syllables.
    private func speech(peak: Float = 0.6, seconds: Double = 2) -> [Float] {
        let raw = (0..<Int(seconds * rate)).map { i -> Float in
            let t = Double(i) / rate
            let buzz = (1...30).reduce(0.0) { $0 + sin(2 * .pi * 120 * Double($1) * t + Double($1 * $1)) / Double($1) }
            return Float(buzz * max(0, sin(2 * .pi * 4 * t)))
        }
        let top = raw.map(abs).max()!
        return raw.map { $0 / top * peak }
    }

    private func db(_ s: [Float]) -> Double {
        10 * log10(s.reduce(0.0) { $0 + Double($1 * $1) } / Double(s.count))
    }

    private func pitch(_ s: [Float]) -> Double {
        let mid = s[(s.count / 4)..<(s.count * 3 / 4)]
        let crossings = zip(mid, mid.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        return Double(crossings) / 2 / (Double(mid.count) / rate)
    }

    func testWithoutPitchOrEffectTheSoundIsTheBareTimeStretch() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), stretch = AVAudioUnitTimePitch()
        stretch.rate = 1.25
        engine.attach(player); engine.attach(stretch)
        engine.connect(player, to: stretch, format: format)
        engine.connect(stretch, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let input = speech(), buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(input.count))!
        buf.frameLength = buf.frameCapacity
        for (i, v) in input.enumerated() { buf.floatChannelData![0][i] = v }
        try engine.start()
        player.scheduleBuffer(buf, completionHandler: nil); player.play()
        let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var bare = [Float]()
        while bare.count < 40000 {
            _ = try engine.renderOffline(4096, to: out)
            bare += UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))
        }
        engine.stop()
        let ours = try OfflineSpeed.render(input, sampleRate: rate, speed: 1.25)
        let lag = Int((stretch.auAudioUnit.latency * rate).rounded())
        XCTAssertEqual(Array(bare.dropFirst(lag).prefix(30000)), Array(ours.prefix(30000)))
    }

    func testPitchMovesThePitchAndNotTheSpeed() throws {
        let tone = (0..<Int(2 * rate)).map { Float(0.5 * sin(2 * .pi * 440 * Double($0) / rate)) }
        for (semitones, speed) in [(-4.0, 1.0), (3.0, 1.0), (-4.0, 1.5)] {
            let wav = OfflineSpeed.encode(tone, sampleRate: rate)
            let out = try OfflineSpeed.decode(OfflineSpeed.character(speed: speed, semitones: semitones, effect: nil, toWAV: wav)).0
            XCTAssertEqual(pitch(out), 440 * pow(2, semitones / 12), accuracy: 12, "\(semitones) at \(speed)")
            XCTAssertEqual(Double(out.count), 2 * rate / speed, accuracy: 0.02 * 2 * rate)
        }
    }

    func testEveryEffectIsHeardAtTheLoudnessItWasGivenAndNeverClips() throws {
        let dry = speech(), loud = speech(peak: 0.98)
        for effect in VoiceEffect.allCases {
            let wet = try OfflineSpeed.render(dry, sampleRate: rate, speed: 1, effect: effect)
            // Plain energy, not loudness, so wider than the 2.5 dB measured on real voices.
            XCTAssertEqual(db(wet), db(dry), accuracy: 4,"\(effect) changes the loudness")
            let difference = zip(wet, dry).map { $0 - $1 }
            XCTAssertGreaterThan(db(difference), db(dry) - 12, "\(effect) does nothing")
            let top = try OfflineSpeed.render(loud, sampleRate: rate, speed: 1, effect: effect).map(abs).max()!
            XCTAssertLessThanOrEqual(top, 1.0, "\(effect) clips")
        }
    }

    /// The volume is the user's: it must turn an effect down, not change its character.
    func testVolumeTurnsAnEffectDownAndNothingElse() throws {
        for effect in VoiceEffect.allCases {
            let full = try OfflineSpeed.render(speech(), sampleRate: rate, speed: 1, effect: effect)
            let quiet = try OfflineSpeed.render(speech(), sampleRate: rate, speed: 1, effect: effect, volume: 0.25)
            let off = zip(full, quiet).map { $0 * 0.25 - $1 }
            XCTAssertLessThan(db(off), db(quiet) - 30, "\(effect)")
        }
    }
}
