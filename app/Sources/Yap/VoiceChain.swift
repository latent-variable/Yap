import AVFoundation

/// A character one agent request can put on its voice (`effect` in `POST /speak`).
/// The names are the API: rename one and callers break.
enum VoiceEffect: String, CaseIterable {
    /// Big and metallic: the voice rings in a steel body, with a growl under it.
    case heavyMachine = "heavy-machine"
    /// Smooth and synthetic: a tight, tuned hum around a clear voice.
    case cleanMachine = "clean-machine"
    /// A cheap old speaker in a work robot: coarse, boxy, mid-heavy.
    case wornMachine = "worn-machine"
    /// A clockwork head: thin and bright, every word rings a small bell.
    case clockwork
    /// A person who is partly machine: their own voice, with a faint tuned hum beside it.
    case halfMachine = "half-machine"
    /// A person over a worn ship's radio: narrow and a little driven.
    case radio

    static let names = allCases.map(\.rawValue)

    /// Echoes so close together that they are heard as one ringing tone, not as echoes.
    struct Comb { var ms: Double; var feedback: Float; var mix: Float }
    struct Band { var type: AVAudioUnitEQFilterType; var hz: Float; var octaves: Float = 1; var gain: Float = 0 }

    struct Recipe {
        /// Parameters of Apple's distortion unit. Whatever is not named is off.
        var distortion: [AudioUnitParameterID: Float]
        var comb: Comb?
        var bands: [Band]
        /// dB that brings speech back to the loudness it had before the effect,
        /// measured over Yap's own voices (docs/ARCHITECTURE.md, *Voice character*).
        var makeup: Float
    }

    var recipe: Recipe {
        switch self {
        case .heavyMachine:
            Recipe(distortion: Self.ring(hz: 38, mix: 34), comb: Comb(ms: 9.5, feedback: 48, mix: 40),
                   bands: [Band(type: .lowShelf, hz: 180, gain: 3), Band(type: .parametric, hz: 1250, octaves: 0.5, gain: 5),
                           Band(type: .parametric, hz: 2900, octaves: 0.6, gain: 5)],
                   makeup: 5.9)
        case .cleanMachine:
            Recipe(distortion: [:], comb: Comb(ms: 4.2, feedback: 55, mix: 44),
                   bands: [Band(type: .highPass, hz: 110), Band(type: .highShelf, hz: 3800, gain: 4)],
                   makeup: 6.6)
        case .wornMachine:
            Recipe(distortion: Self.ring(hz: 70, mix: 16).merging(
                       [kDistortionParam_Decimation: 12, kDistortionParam_DecimationMix: 18]) { a, _ in a },
                   comb: Comb(ms: 1.7, feedback: 35, mix: 34),
                   bands: [Band(type: .highPass, hz: 170), Band(type: .lowPass, hz: 5200),
                           Band(type: .parametric, hz: 900, octaves: 1, gain: 4)],
                   makeup: 8.9)
        case .clockwork:
            Recipe(distortion: [:], comb: Comb(ms: 1.25, feedback: 62, mix: 42),
                   bands: [Band(type: .highPass, hz: 190), Band(type: .parametric, hz: 2400, octaves: 0.4, gain: 6),
                           Band(type: .highShelf, hz: 5000, gain: 4)],
                   makeup: 9.9)
        case .halfMachine:
            Recipe(distortion: [:], comb: Comb(ms: 3.1, feedback: 45, mix: 24),
                   bands: [Band(type: .highPass, hz: 100), Band(type: .highShelf, hz: 4200, gain: 2)],
                   makeup: 8.3)
        case .radio:
            Recipe(distortion: [kDistortionParam_CubicTerm: 3, kDistortionParam_PolynomialMix: 14,
                                kDistortionParam_SoftClipGain: 3],
                   bands: [Band(type: .highPass, hz: 240), Band(type: .lowPass, hz: 4600),
                           Band(type: .parametric, hz: 1900, octaves: 1.2, gain: 3)],
                   makeup: -0.2)
        }
    }

    private static func ring(hz: Float, mix: Float) -> [AudioUnitParameterID: Float] {
        [kDistortionParam_RingModFreq1: hz, kDistortionParam_RingModFreq2: hz,
         kDistortionParam_RingModBalance: 50, kDistortionParam_RingModMix: mix]
    }
}

/// What a voice passes through between the player node and the mixer: the time
/// stretch, which also shifts pitch, and one request's `VoiceEffect` when it asked
/// for one. The live player and the offline render share it, so a rendered file is
/// what is heard. Without an effect its units are not in the signal path at all.
final class VoiceChain {
    let time = AVAudioUnitTimePitch()
    private let distortion = AVAudioUnitDistortion()
    // Not the distortion unit's own delay: that one is a single echo, so it cannot ring.
    private let comb = AVAudioUnitDelay()
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    /// Gives the loudness back and holds the peaks an effect adds below clipping.
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private(set) var effect: VoiceEffect?
    private var effects: [AVAudioUnitEffect] { [distortion, comb, eq, limiter] }

    /// Attach the units and wire `source` through them to the main mixer.
    func install(in engine: AVAudioEngine, from source: AVAudioNode, format: AVAudioFormat) {
        engine.attach(time)
        for unit in effects { engine.attach(unit) }
        wire(in: engine, from: source, format: format)
    }

    /// Choose the effect. The caller rewires (`wire`) when this returns true.
    func choose(_ next: VoiceEffect?) -> Bool {
        guard next != effect else { return false }
        effect = next
        guard let r = next?.recipe else { return true }
        for (p, off) in Self.distortionOff { set(distortion, p, r.distortion[p] ?? off) }
        comb.bypass = r.comb == nil
        if let c = r.comb {
            comb.delayTime = c.ms / 1000
            comb.feedback = c.feedback
            comb.wetDryMix = c.mix
            comb.lowPassCutoff = 9000
        }
        for (i, band) in eq.bands.enumerated() {
            band.bypass = i >= r.bands.count
            guard i < r.bands.count else { continue }
            let b = r.bands[i]
            band.filterType = b.type; band.frequency = b.hz; band.bandwidth = b.octaves; band.gain = b.gain
        }
        set(limiter, kLimiterParam_AttackTime, 0.002)
        set(limiter, kLimiterParam_DecayTime, 0.03)
        set(limiter, kLimiterParam_PreGain, r.makeup)
        return true
    }

    func wire(in engine: AVAudioEngine, from source: AVAudioNode, format: AVAudioFormat) {
        var last: AVAudioNode = source
        for unit in [time] + (effect == nil ? [] : effects) as [AVAudioNode] {
            engine.connect(last, to: unit, format: format)
            last = unit
        }
        engine.connect(last, to: engine.mainMixerNode, format: format)
    }

    /// Drop what the effect still holds, so one read's ring never opens the next.
    func reset() {
        if effect != nil { effects.forEach { $0.reset() } }
    }

    /// Every stage of the distortion unit at the value that does nothing.
    private static let distortionOff: [AudioUnitParameterID: Float] = [
        kDistortionParam_Delay: 0.1, kDistortionParam_Decay: 1, kDistortionParam_DelayMix: 0,
        kDistortionParam_Decimation: 0, kDistortionParam_Rounding: 0, kDistortionParam_DecimationMix: 0,
        kDistortionParam_LinearTerm: 1, kDistortionParam_SquaredTerm: 0, kDistortionParam_CubicTerm: 0, kDistortionParam_PolynomialMix: 0,
        kDistortionParam_RingModFreq1: 100, kDistortionParam_RingModFreq2: 100, kDistortionParam_RingModBalance: 50, kDistortionParam_RingModMix: 0,
        kDistortionParam_SoftClipGain: -6, kDistortionParam_FinalMix: 100,
    ]

    private func set(_ unit: AVAudioUnitEffect, _ p: AudioUnitParameterID, _ value: Float) {
        AudioUnitSetParameter(unit.audioUnit, p, kAudioUnitScope_Global, 0, value, 0)
    }
}
