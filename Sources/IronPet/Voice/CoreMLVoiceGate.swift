import CoreML
import Foundation
import IronPetCore

/// The voice gate's model on Core ML, on the CPU only: one sentence takes a few milliseconds, and the GPU or the Neural Engine would
/// add a start-up cost for no gain. It loads `VoiceGate.mlmodelc` on first use.
// @unchecked Sendable: `loaded` is only read and written under `lock`; `modelURL` is immutable.
final class CoreMLVoiceGate: VoiceGateClassifier, @unchecked Sendable {
    private let modelURL: URL
    private let lock = NSLock()
    private var loaded: MLModel?

    init(modelURL: URL) { self.modelURL = modelURL }

    /// The gate from the app's `Contents/Resources/voice-gate/`, or one with no model and the reason, when the folder is missing
    /// (as under `swift run`) or unreadable. `bundle.sh` puts the folder there.
    static func bundled(in folder: URL? = Bundle.main.resourceURL?.appendingPathComponent("voice-gate")) -> VoiceGate {
        guard let folder else { return VoiceGate(unavailableReason: "the app has no resources folder") }
        let model = folder.appendingPathComponent("VoiceGate.mlmodelc")
        do {
            let tokenizer = try VoiceGateTokenizer(tokenizerJSON: Data(contentsOf: folder.appendingPathComponent("tokenizer.json")),
                                                   configJSON: Data(contentsOf: folder.appendingPathComponent("config.json")))
            guard FileManager.default.fileExists(atPath: model.path) else { throw CocoaError(.fileNoSuchFile) }
            return VoiceGate(classifier: CoreMLVoiceGate(modelURL: model), tokenizer: tokenizer)
        } catch {
            let reason = "the model is missing from \(folder.path): \(error.localizedDescription)"
            // `VoiceGate` logs the reason once, when it is first used.
            return VoiceGate(unavailableReason: reason)
        }
    }

    func probabilities(for tokens: VoiceGateTokens) async throws -> [Float] {
        let model = try load()
        let length = tokens.ids.count
        let ids = try MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32)
        for index in 0..<length {
            ids[index] = NSNumber(value: tokens.ids[index])
            mask[index] = NSNumber(value: tokens.mask[index])
        }
        let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask])
        let output = try await model.prediction(from: input)
        guard let probs = output.featureValue(for: "probs")?.multiArrayValue else { throw CocoaError(.coderValueNotFound) }
        return (0..<probs.count).map { probs[$0].floatValue }
    }

    private func load() throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let model = try MLModel(contentsOf: modelURL, configuration: configuration)
        loaded = model
        return model
    }
}
