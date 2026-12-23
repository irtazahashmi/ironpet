import Foundation
import IronPetKit

/// Cuts a growing stream of 16 kHz samples into pieces at quiet moments, so each piece can be transcribed while the user
/// is still talking. A cut falls in the middle of a dip in loudness, between two words, and the pieces do not overlap, so
/// no word is lost or heard twice where two pieces meet.
package struct PieceCutter {
    package init() {}

    /// A piece is never cut before this much audio has gathered.
    package static let minPiece: TimeInterval = 4
    /// With no quiet moment by now, the quietest one in the last stretch is used anyway.
    package static let maxPiece: TimeInterval = 12
    /// How far back from the newest audio a quiet moment is looked for.
    static let lookBack: TimeInterval = 1
    static let window: TimeInterval = 0.12
    static let step: TimeInterval = 0.04
    /// A window is quiet when its RMS is under this share of the pending audio's RMS.
    static let quietShare = 0.2

    private var pending: [Int16] = []

    package var pendingSampleCount: Int { pending.count }

    /// Adds samples without cutting.
    package mutating func append(_ samples: [Int16]) { pending += samples }

    /// Adds samples. Returns a piece, as a WAV, when a quiet moment came after enough audio.
    package mutating func feed(_ samples: [Int16]) -> Data? {
        append(samples)
        let rate = Double(WAV.sampleRate)
        guard Double(pending.count) / rate >= Self.minPiece else { return nil }
        let size = Int(Self.window * rate)
        let stride = max(1, Int(Self.step * rate))
        let from = max(0, pending.count - Int(Self.lookBack * rate))
        guard pending.count - size >= from else { return nil }
        var best: (start: Int, rms: Double)?
        var start = from
        while start + size <= pending.count {
            let level = SpeechCleanup.rms(pending[start..<start + size])
            if best == nil || level < best!.rms { best = (start, level) }
            start += stride
        }
        guard let best else { return nil }
        let overall = SpeechCleanup.rms(pending[...])
        let forced = Double(pending.count) / rate >= Self.maxPiece
        guard forced || best.rms < overall * Self.quietShare else { return nil }
        let cut = best.start + size / 2
        let piece = Array(pending[..<cut])
        pending.removeFirst(cut)
        return WAV.encode(piece)
    }

    /// The audio after the last cut, or nil when none is left.
    package mutating func flush() -> Data? {
        defer { pending = [] }
        return pending.isEmpty ? nil : WAV.encode(pending)
    }

    package mutating func reset() { pending = [] }
}

/// One stretch of speech that is transcribed in pieces while it is still being recorded. `add` starts a piece's request at
/// once, so when the speech ends only the last piece is left to wait for.
///
/// A server that cannot transcribe a short piece makes `text()` send the whole clip in one request, as before pieces
/// existed, so streaming never makes a transcript worse than the old path.
@MainActor
package final class StreamedClip {
    private let transcribe: (Data) async throws -> String
    private var pieces: [(wav: Data, task: Task<String, Error>)] = []

    /// When the clip's first audio came in, for judging what the clip heard against what was playing.
    package let began: Date

    package init(began: Date = Date(), transcribe: @escaping (Data) async throws -> String) {
        self.began = began
        self.transcribe = transcribe
    }

    package var isEmpty: Bool { pieces.isEmpty }
    package var pieceCount: Int { pieces.count }

    /// Starts transcribing `wav`, the next piece of the clip.
    package func add(_ wav: Data) {
        let transcribe = transcribe
        pieces.append((wav, Task { try await transcribe(wav) }))
    }

    /// The whole clip's text. Waits for the pieces still running.
    package func text() async throws -> String {
        var texts: [String] = []
        do {
            for piece in pieces { texts.append(try await piece.task.value) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard pieces.count > 1 else { throw error }
            cancel()
            return Self.clean(try await transcribe(Self.whole(pieces.map(\.wav))))
        }
        return Self.join(texts)
    }

    /// Abandons the requests in flight.
    package func cancel() {
        for piece in pieces { piece.task.cancel() }
    }

    /// The pieces' texts as one, in order. Pieces end at pauses, so they are joined with a space and nothing is merged.
    package nonisolated static func join(_ texts: [String]) -> String {
        texts.map(clean).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private nonisolated static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The pieces' audio as one WAV.
    package nonisolated static func whole(_ wavs: [Data]) -> Data {
        WAV.encode(wavs.flatMap { WAV.samples(of: $0) })
    }
}
