import Foundation

/// One speaker found inside a single chunk. The ids are local to the chunk: "1" in one chunk and "1" in the next
/// are unrelated until `MeetingSpeakerTable` links them by voice.
public struct ChunkSpeaker: Equatable {
    public init(localId: String, embedding: [Float], turns: [ClosedRange<TimeInterval>]) {
        self.localId = localId
        self.embedding = embedding
        self.turns = turns
    }

    public var localId: String
    /// One embedding for the whole speaker, the duration-weighted mean over their segments.
    public var embedding: [Float]
    /// Seconds from the start of the chunk.
    public var turns: [ClosedRange<TimeInterval>]

    public var seconds: TimeInterval { turns.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }
    public var longestTurn: ClosedRange<TimeInterval>? { turns.max { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound } }
}

public struct ChunkDiarization: Equatable {
    public init(speakers: [ChunkSpeaker]) {
        self.speakers = speakers
    }

    public var speakers: [ChunkSpeaker]
}

public protocol SpeakerDiarizing: Sendable {
    /// Splits a chunk's WAV into speakers. Throws when the models are missing or the audio cannot be read.
    func diarize(wav: URL) async throws -> ChunkDiarization
}
