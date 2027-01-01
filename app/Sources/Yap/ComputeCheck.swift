import CoreML
import FluidAudio
import Foundation

/// Where a dictation model's work really goes on this Mac. A model asks for the Neural
/// Engine and macOS may quietly say no and use the processor, so this reads macOS's own
/// plan for the encoder, the part that is nearly all of the work.
enum ComputeCheck {
    struct Share: Equatable, Sendable {
        let device: String
        let percent: Int
        var label: String { percent >= 100 ? device : "\(device) \(percent)%" }
    }

    /// Takes 5 to 25 seconds the first time: macOS prepares the model again to answer.
    static func run(_ encoder: URL, units: MLComputeUnits = .cpuAndNeuralEngine) async -> Share? {
        guard #available(macOS 14.4, *), FileManager.default.fileExists(atPath: encoder.path) else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = units
        guard let plan = try? await MLComputePlan.load(contentsOf: encoder, configuration: config),
              case .program(let program) = plan.modelStructure else { return nil }
        var cost: [String: Double] = [:]
        func walk(_ block: MLModelStructure.Program.Block) {
            for op in block.operations {
                op.blocks.forEach(walk)
                guard let device = plan.deviceUsage(for: op)?.preferred else { continue }
                let name = switch device {
                case .neuralEngine: "Neural Engine"
                case .gpu: "GPU"
                case .cpu: "CPU"
                @unknown default: "Other"
                }
                cost[name, default: 0] += plan.estimatedCost(of: op)?.weight ?? 0
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return mainDevice(cost)
    }

    /// The device doing most of the work, rounded down so 99.9% never reads as all of it.
    static func mainDevice(_ cost: [String: Double]) -> Share? {
        let total = cost.values.reduce(0, +)
        guard total > 0, let top = cost.max(by: { $0.value < $1.value }) else { return nil }
        return Share(device: top.key, percent: Int(top.value / total * 100))
    }
}

extension Dictation.EngineChoice {
    /// The encoder behind the live words.
    var liveEncoder: URL {
        switch self {
        case .english:
            return Dictation.modelsDirOnDisk.appending(path: "parakeet-eou-streaming")
                .appending(path: Repo.parakeetEou160.folderName).appending(path: "streaming_encoder.mlmodelc")
        case .multilingual:
            let c = Self.multilingualLive
            return Dictation.modelsDirOnDisk.appending(path: c.family.repo.folderName)
                .appending(path: c.family.streamingEncoderFile(precision: .int8, contextSuffix: c.contextSuffix))
        }
    }
    /// Flash loads with no preference; the others ask for the Neural Engine.
    var liveUnits: MLComputeUnits { self == .english ? .all : .cpuAndNeuralEngine }
}
