import Foundation
import IronPetKit

/// Reads the length of WAV chunks. `MeetingImporter.importRecording` awaits it through `Task.detached`, so a long recording is
/// measured off the main thread, and only the 44-byte header of each chunk is read.
enum MeetingChunkLengths {
    /// The seconds of audio in all `chunks`. A file that is not one of ours counts as 0, as `WAV.duration(of:)` does.
    static func seconds(of chunks: [URL]) -> TimeInterval {
        chunks.reduce(0) { $0 + seconds(of: $1) }
    }

    static func seconds(of chunk: URL) -> TimeInterval {
        guard let handle = try? FileHandle(forReadingFrom: chunk) else { return 0 }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 44), header.count == 44,
              let end = try? handle.seekToEnd() else { return 0 }
        // `WAV.duration(of:)` reads the sample rate from the header and the length from the byte count; give it the same two numbers.
        let rate = header.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        guard header.prefix(4) == Data("RIFF".utf8), rate > 0 else { return 0 }
        return Double(Int(end) - 44) / 2 / Double(rate)
    }
}
