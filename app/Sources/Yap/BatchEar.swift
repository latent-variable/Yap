import AVFoundation
import FluidAudio

/// The accurate speech model behind the inserted text, whichever family it is from.
/// Everything that decodes a finished piece of audio goes through here, so a model
/// is chosen in one place (`Dictation.EngineChoice.finalModel`).
struct BatchEar: Sendable {
    enum Model: String, Sendable, CaseIterable {
        case unified   // Parakeet Unified: English, the fewest wrong words of those measured
        case v2        // Parakeet TDT v2: English, what came before; used until Unified is on disk
        case v3        // Parakeet TDT v3: 25 languages

        var name: String {
            switch self { case .unified: "Parakeet Unified"; case .v2: "Parakeet TDT v2"; case .v3: "Parakeet TDT v3" }
        }

        /// Does it skip whole phrases, so `DictationHoles` must look for them? The TDT
        /// models do. Unified skipped 1 in 1,925 decodes, and its looser word times made
        /// the repair see holes that were not there: 199 of 212 repairs hurt the text.
        var skipsPhrases: Bool { self != .unified }

        fileprivate var tdt: AsrModelVersion? {
            switch self { case .unified: nil; case .v2: .v2; case .v3: .v3 }
        }

        private static let config = UnifiedConfig()
        fileprivate static var unifiedFolder: URL {
            Dictation.modelsDirOnDisk.appendingPathComponent(config.family.repo.folderName, isDirectory: true)
        }

        /// The part that does nearly all the work, for `ComputeCheck`.
        var encoder: URL {
            if let tdt { return AsrModels.defaultCacheDirectory(for: tdt).appending(path: "Encoder.mlmodelc") }
            return Self.unifiedFolder.appending(path: Self.config.family.offlineEncoderFile(precision: .int8))
        }

        var onDisk: Bool {
            if let tdt { return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: tdt), version: tdt) }
            let f = Self.config.family
            return [f.offlineEncoderFile(precision: .int8), f.decoderFile, f.jointDecisionFile, f.vocab]
                .allSatisfy { FileManager.default.fileExists(atPath: Self.unifiedFolder.appendingPathComponent($0).path) }
        }
    }

    private enum Engine: Sendable { case tdt(AsrManager), unified(UnifiedAsrManager) }
    let model: Model
    private let engine: Engine

    /// Load a model, downloading it first unless `download` is false.
    static func load(_ model: Model, download: Bool = true) async throws -> BatchEar {
        if let version = model.tdt {
            let files = download ? try await AsrModels.downloadAndLoad(version: version)
                : try await AsrModels.load(from: AsrModels.defaultCacheDirectory(for: version), version: version)
            let asr = AsrManager(config: .default)
            try await asr.loadModels(files)
            return BatchEar(model: model, engine: .tdt(asr))
        }
        let asr = UnifiedAsrManager()
        if download { try await asr.loadModels(to: Dictation.modelsDirOnDisk) }
        else { try await asr.loadModels(from: Model.unifiedFolder) }
        return BatchEar(model: model, engine: .unified(asr))
    }

    /// Any format; resampled to what the model hears.
    func transcribe(_ audio: AVAudioPCMBuffer) async throws -> ASRResult {
        try await transcribe(try AudioConverter().resampleBuffer(audio))
    }

    /// 16 kHz mono.
    func transcribe(_ samples: [Float]) async throws -> ASRResult {
        switch engine {
        case .tdt(let asr):
            var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            return try await asr.transcribe(samples, decoderState: &state, language: nil)
        case .unified(let asr):
            let r = try await asr.transcribeDetailed(samples)
            return ASRResult(text: r.text, confidence: r.confidence, duration: r.duration, processingTime: r.processingTime,
                             tokenTimings: r.tokenTimings.map { Self.earlier($0, by: Self.unifiedLate) })
        }
    }

    /// Unified names a word this much later than v2 does: the median over 1,290 words
    /// both heard alike. `DictationTail`,
    /// `DictationHoles` and `WordEar` are tuned to v2's times, so give them those.
    static let unifiedLate = 0.32

    static func earlier(_ timings: [TokenTiming], by late: Double) -> [TokenTiming] {
        timings.map {
            TokenTiming(token: $0.token, tokenId: $0.tokenId, startTime: max(0, $0.startTime - late),
                        endTime: max(0, $0.endTime - late), confidence: $0.confidence)
        }
    }
}
