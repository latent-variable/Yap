import AVFoundation

/// Applies playback speed and pitch to an exported WAV, offline, through the same
/// AVAudioUnitTimePitch the live player uses, so a saved file matches what the
/// user heard. The backend synthesizes the export at 1.0x for both engines,
/// exactly as it does for playback.
enum OfflineSpeed {
    enum Failure: Error { case unreadable, render(String) }

    /// Speeds within this of 1.0 skip the render: the file is already right.
    static let identityTolerance = 0.001

    /// `wav` is the backend's int16 mono WAV. Returns a WAV of the same shape
    /// (int16 mono, same sample rate) at `1/speed` of the duration.
    static func apply(speed: Double, pitchCents: Float = 0, toWAV wav: Data) throws -> Data {
        if abs(speed - 1.0) < identityTolerance, abs(pitchCents) < 0.01 { return wav }
        let (samples, rate) = try decode(wav)
        if samples.isEmpty { return wav }
        let out = try render(samples, sampleRate: rate, speed: Float(max(0.25, min(4.0, speed))),
                             cents: pitchCents)
        return encode(out, sampleRate: rate)
    }

    // MARK: render

    /// Everything one read can ask of the player, rendered to a file (`--voicerender`).
    static func character(speed: Double, semitones: Double, effect: VoiceEffect?, toWAV wav: Data) throws -> Data {
        let (samples, rate) = try decode(wav)
        if samples.isEmpty { return wav }
        return encode(try render(samples, sampleRate: rate, speed: Float(max(0.25, min(4.0, speed))),
                                 cents: Float(semitones * 100), effect: effect), sampleRate: rate)
    }

    static func render(_ samples: [Float], sampleRate: Double, speed: Float, cents: Float = 0,
                       effect: VoiceEffect? = nil, volume: Float = 1) throws -> [Float] {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                   channels: 1, interleaved: false)!
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let chain = VoiceChain()
        chain.time.rate = speed
        chain.time.pitch = cents
        player.volume = volume
        _ = chain.choose(effect)
        engine.attach(player)
        chain.install(in: engine, from: player, format: format)
        let chunk: AVAudioFrameCount = 4096
        do { try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: chunk) }
        catch { throw Failure.render("manual rendering: \(error.localizedDescription)") }

        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = input.floatChannelData?[0] else { throw Failure.render("input buffer") }
        samples.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: samples.count) }
        input.frameLength = AVAudioFrameCount(samples.count)

        do { try engine.start() } catch { throw Failure.render("engine start: \(error.localizedDescription)") }
        defer { engine.stop() }
        player.scheduleBuffer(input, completionHandler: nil)
        player.play()

        // The unit delays its output by its latency: drop that many leading frames
        // and render as many past the end, so neither the first nor the last
        // samples are lost.
        let latency = Int((chain.time.auAudioUnit.latency * sampleRate).rounded())
        let wanted = Int((Double(samples.count) / Double(speed)).rounded(.up))
        let total = latency + wanted
        guard let buf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: chunk)
        else { throw Failure.render("output buffer") }
        var out = [Float](); out.reserveCapacity(total)
        while out.count < total {
            let n = AVAudioFrameCount(min(Int(chunk), total - out.count))
            let status = try engine.renderOffline(n, to: buf)
            guard status == .success, let p = buf.floatChannelData?[0] else {
                throw Failure.render("render status \(status.rawValue)")
            }
            out.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(buf.frameLength)))
        }
        return Array(out.dropFirst(latency))
    }

    // MARK: WAV (int16 mono)

    static func decode(_ d: Data) throws -> ([Float], Double) {
        func u16(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard d.count >= 12, d[0...3].elementsEqual("RIFF".utf8), d[8...11].elementsEqual("WAVE".utf8)
        else { throw Failure.unreadable }
        var o = 12
        var rate = 0, channels = 0, bits = 0
        while o + 8 <= d.count {
            let id = String(decoding: d[o..<o + 4], as: UTF8.self)
            let size = u32(o + 4)
            let body = o + 8
            if id == "fmt ", body + 16 <= d.count {
                channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
            } else if id == "data" {
                guard rate > 0, channels == 1, bits == 16 else { throw Failure.unreadable }
                let end = min(d.count, body + size) & ~1
                var s = [Float](); s.reserveCapacity(max(0, end - body) / 2)
                var i = body
                while i + 1 < end {
                    s.append(Float(Int16(bitPattern: UInt16(d[i]) | UInt16(d[i + 1]) << 8)) / 32768)
                    i += 2
                }
                return (s, Double(rate))
            }
            o = body + size + (size & 1)
        }
        throw Failure.unreadable
    }

    static func encode(_ samples: [Float], sampleRate: Double) -> Data {
        var d = Data()
        func put32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func put16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = samples.count * 2
        d.append(contentsOf: "RIFF".utf8); put32(36 + bytes); d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8); put32(16); put16(1); put16(1)
        put32(Int(sampleRate)); put32(Int(sampleRate) * 2); put16(2); put16(16)
        d.append(contentsOf: "data".utf8); put32(bytes)
        for f in samples {
            put16(Int(UInt16(bitPattern: Int16(max(-32768, min(32767, (f * 32768).rounded()))))))
        }
        return d
    }
}
