import Foundation
import IronPetCore
import IronPetKit

/// Splits a call's chunk into speakers on a Windows or Linux server: the helper transcribes the chunk, the segment times become the
/// turns, the helper embeds each turn of one second or more, and turns whose voices are close join one speaker.
package struct HelperDiarizer: SpeakerDiarizing {
    /// Two turns at or above this cosine similarity are the same speaker. It is the Mac's `sameInMeeting`. Made-up voices (six
    /// Supertonic-3 voices, four sentences each, whole sentences embedded) gave 0.746 to 0.887 for one voice and at most 0.624 for two
    /// voices, so 0.70 separates them with room on both sides.
    package static let sameSpeaker: Float = SpeakerThresholds.sameInMeeting
    /// The embedding model of the voices this host stores. A Mac that shares the database has its own id, and neither touches the other's rows.
    package static let voiceModelId = "ironpet-speech-wespeaker-resnet34-lm-v1"
    /// A turn shorter than this has too little voice to compare.
    package static let minimumSeconds: TimeInterval = 1.0

    private let helper: SpeechHelperTransport
    private let model: @Sendable () async -> String

    package init(helper: SpeechHelperTransport, model: @escaping @Sendable () async -> String = { "whisper-small" }) {
        self.helper = helper
        self.model = model
    }

    package func diarize(wav: URL) async throws -> ChunkDiarization {
        let spoken: [String: Any]
        do { spoken = try await helper.request("transcribe", ["wav": wav.path, "model": await model()]) } catch { throw HelperSpeechEngine.translate(error, transcribing: true) }
        let segments = HelperSpeechEngine.segments(from: spoken)
        let turns = segments.filter { $0.end - $0.start >= Self.minimumSeconds }
        guard !turns.isEmpty else { return ChunkDiarization(speakers: []) }
        let embedded: [String: Any]
        do { embedded = try await helper.request("embed", ["wav": wav.path, "ranges": turns.map { [$0.start, $0.end] }]) } catch { throw HelperSpeechEngine.translate(error) }
        let vectors = (embedded["embeddings"] as? [Any] ?? []).map { ($0 as? [NSNumber])?.map(\.floatValue) }
        return Self.cluster(turns: turns.map { $0.start...$0.end }, embeddings: vectors)
    }

    /// Joins turns into speakers, in order. Each turn goes to the speaker with the closest mean voice when that is at or above
    /// `sameSpeaker`, and starts a new speaker otherwise. A speaker's embedding is the duration weighted mean of its turns.
    static func cluster(turns: [ClosedRange<TimeInterval>], embeddings: [[Float]?]) -> ChunkDiarization {
        struct Group { var sum: [Float]; var weight: Float; var turns: [ClosedRange<TimeInterval>] }
        var groups: [Group] = []
        for (turn, embedding) in zip(turns, embeddings) {
            guard let embedding, !embedding.isEmpty else { continue }
            let unit = SpeakerMatcher.normalized(embedding)
            let weight = Float(turn.upperBound - turn.lowerBound)
            let scored = groups.enumerated().map { ($0.offset, SpeakerMatcher.cosine(SpeakerMatcher.normalized($0.element.sum), unit)) }
            if let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= sameSpeaker {
                groups[best.0].sum = zip(groups[best.0].sum, unit).map { $0 + $1 * weight }
                groups[best.0].weight += weight
                groups[best.0].turns.append(turn)
            } else {
                groups.append(Group(sum: unit.map { $0 * weight }, weight: weight, turns: [turn]))
            }
        }
        let speakers = groups.enumerated().map { index, group in
            ChunkSpeaker(localId: String(index + 1), embedding: SpeakerMatcher.normalized(group.sum), turns: group.turns)
        }
        return ChunkDiarization(speakers: speakers)
    }
}
