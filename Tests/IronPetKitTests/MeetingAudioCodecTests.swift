import XCTest
@testable import IronPetKit

/// Sync step 7c (#764): the compressed form of a meeting's audio is small, and what a device decodes from it is what the transcribers read.
final class MeetingAudioCodecTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-codec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Chunks of a call: `mic-NNN.wav` and `them-NNN.wav` for each number, 30 seconds each, as `TrackRecorder` writes them.
    private func writeCall(chunks: Int, seconds: Double = 30) throws {
        let chunk = AudioFixture.wav(seconds: seconds) // made once, not per file: 30 seconds of tone is 480,000 sines
        for index in 0..<chunks {
            try chunk.write(to: dir.appendingPathComponent(String(format: "mic-%03d.wav", index)))
            try chunk.write(to: dir.appendingPathComponent(String(format: "them-%03d.wav", index)))
        }
    }

    func testTheChunksOfBothTracksAreGroupedByNumber() throws {
        try writeCall(chunks: 3, seconds: 1)
        try AudioFixture.wav(seconds: 1).write(to: dir.appendingPathComponent("room-007.wav"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("transcript.md"))
        let groups = MeetingAudioChunks.groups(in: dir).map { $0.map(\.lastPathComponent) }
        XCTAssertEqual(groups, [["mic-000.wav", "them-000.wav"], ["mic-001.wav", "them-001.wav"], ["mic-002.wav", "them-002.wav"], ["room-007.wav"]])
    }

    func testMixingAddsTheTracksAndClampsAtTheLimits() throws {
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try WAV.encode([1000, 30_000, -30_000]).write(to: a)
        try WAV.encode([500, 10_000, -10_000, 7]).write(to: b)
        XCTAssertEqual(MeetingAudioChunks.mix([a, b]), [1500, Int16.max, Int16.min, 7], "the shorter track is padded with silence")
    }

    /// S1: a scaled recording (5 minutes of each track, 19 MB of WAV) is far smaller compressed.
    func testACallIsAFractionOfItsWAVSize() throws {
        try writeCall(chunks: 10)
        let wavBytes = try MeetingAudioChunks.groups(in: dir).flatMap { $0 }.reduce(0) { $0 + (try Data(contentsOf: $1)).count }
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(groups: MeetingAudioChunks.groups(in: dir), to: target)
        let size = try XCTUnwrap(MeetingAudioReceiver.size(target))
        XCTAssertLessThan(Double(size), Double(wavBytes) * 0.1, "\(size) bytes against \(wavBytes) of WAV")
        // An hour at this rate: about 14 MB for both tracks together, against 230 MB of WAV.
        XCTAssertLessThan(Double(size) / 300 * 3600, 20_000_000)
    }

    /// S5: the file decodes to 16 kHz float samples of the length and loudness of the recording.
    func testTheCompressedFileDecodesToSixteenKilohertzSamples() throws {
        try writeCall(chunks: 2, seconds: 10)
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(groups: MeetingAudioChunks.groups(in: dir), to: target)
        let samples = try AACMeetingAudio.decode(target)
        XCTAssertEqual(Double(samples.count), 20 * 16_000, accuracy: 0.02 * 20 * 16_000, "20 seconds at 16 kHz")
        XCTAssertLessThanOrEqual(samples.map(abs).max() ?? 2, 1.0, "floats in the range the transcribers read")
        let rms = (samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count)).squareRoot()
        XCTAssertGreaterThan(rms, 0.05, "the tones survive compression")
        XCTAssertEqual(PCMSamples.floats(fromWAV: try AudioFixture.wav(seconds: 1)).count, 16_000, "the same reader format as the WAV path")
    }

    func testAnEmptyRecordingMakesNoFile() throws {
        let target = dir.appendingPathComponent("audio.m4a")
        XCTAssertThrowsError(try AACMeetingAudio().encode(groups: [], to: target))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "no half file is left")
    }
}
