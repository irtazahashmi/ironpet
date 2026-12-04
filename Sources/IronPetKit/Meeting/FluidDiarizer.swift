#if canImport(FluidAudio)
import FluidAudio
import Foundation

/// FluidAudio's offline pipeline (a Core ML port of pyannote community-1 with WeSpeaker embeddings). The manager is
/// created on first use and kept, because loading the models costs more than diarizing a chunk.
public actor FluidDiarizer: SpeakerDiarizing {
    private var manager: OfflineDiarizerManager?

    public init() {}

    public func diarize(wav: URL) async throws -> ChunkDiarization {
        let manager = try await loadedManager()
        let result = try await manager.process(wav)
        return Self.group(result.segments.map {
            (speaker: $0.speakerId, start: TimeInterval($0.startTimeSeconds), end: TimeInterval($0.endTimeSeconds), embedding: $0.embedding)
        })
    }

    private func loadedManager() async throws -> OfflineDiarizerManager {
        if let manager { return manager }
        let fresh = OfflineDiarizerManager()
        // Loads from the cache the Settings toggle filled. `SpeakerModels.isReady` is checked before a meeting calls this.
        try await fresh.prepareModels()
        manager = fresh
        return fresh
    }

    /// Groups FluidAudio's segments by speaker. Exposed for tests.
    package nonisolated static func group(_ segments: [(speaker: String, start: TimeInterval, end: TimeInterval, embedding: [Float])]) -> ChunkDiarization {
        var order: [String] = []
        var turns: [String: [ClosedRange<TimeInterval>]] = [:]
        var sums: [String: [Float]] = [:]
        var weights: [String: Float] = [:]
        for segment in segments where segment.end > segment.start {
            let length = Float(segment.end - segment.start)
            if turns[segment.speaker] == nil { order.append(segment.speaker) }
            turns[segment.speaker, default: []].append(segment.start...segment.end)
            guard !segment.embedding.isEmpty else { continue }
            var sum = sums[segment.speaker] ?? [Float](repeating: 0, count: segment.embedding.count)
            guard sum.count == segment.embedding.count else { continue }
            for index in sum.indices { sum[index] += segment.embedding[index] * length }
            sums[segment.speaker] = sum
            weights[segment.speaker, default: 0] += length
        }
        let speakers = order.map { id in
            ChunkSpeaker(localId: id, embedding: SpeakerMatcher.normalized(sums[id] ?? []), turns: turns[id] ?? [])
        }
        return ChunkDiarization(speakers: speakers)
    }
}
#endif
