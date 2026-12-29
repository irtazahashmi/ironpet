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

    // MARK: Stereo calls (#1319)

    /// A made-up track: a sine of `hz` for `seconds`, as a WAV at the recorder's rate.
    private func tone(_ hz: Double, seconds: Double, to name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try WAV.encode((0..<Int(seconds * 16_000)).map { Int16(sin(Double($0) * 2 * .pi * hz / 16_000) * 10_000) }).write(to: url)
        return url
    }

    private func rms(_ samples: [Int16]) -> Double {
        (samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(samples.count, 1))).squareRoot()
    }

    /// S1: a call with chunks of different lengths in each track becomes a stereo file that reads to the end with the longer track's length.
    func testACallEncodesToStereoWithTheLengthOfTheLongerTrack() throws {
        let mic = [try tone(440, seconds: 3, to: "mic-001.wav"), try tone(440, seconds: 2, to: "mic-002.wav")]
        let them = [try tone(880, seconds: 4, to: "them-001.wav")]
        let target = dir.appendingPathComponent("audio.m4a")
        let encoder = AACMeetingAudio()
        try encoder.encode(tracks: [mic, them], to: target)
        let info = try XCTUnwrap(encoder.inspect(target))
        XCTAssertEqual(info.channels, 2)
        XCTAssertEqual(info.seconds, 5, accuracy: 0.1, "the longer track, 3 s plus 2 s")
        XCTAssertLessThan(try XCTUnwrap(MeetingAudioReceiver.size(target)), 50_000)
    }

    /// S2: the channels decode apart, with the tone of each side in its own run of chunks and the shorter side padded with silence.
    func testAStereoFileDecodesIntoOneRunOfChunksForEachSide() throws {
        let mic = try tone(440, seconds: 5, to: "mic-001.wav"), them = try tone(1760, seconds: 3, to: "them-001.wav")
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(tracks: [[mic], [them]], to: target)
        let out = dir.appendingPathComponent("decoded", isDirectory: true)
        try AACMeetingAudio.writeChunks(from: target, into: out)
        let names = try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
        XCTAssertEqual(names, ["mic-001.wav", "them-001.wav"], "each side is one chunk of under 30 s")
        let lengths = try names.map { WAV.samples(of: try Data(contentsOf: out.appendingPathComponent($0))).count }
        XCTAssertEqual(Double(lengths[0]), 5 * 16_000, accuracy: 1_600)
        XCTAssertEqual(Double(lengths[1]), 5 * 16_000, accuracy: 1_600, "the shorter side is padded with silence to the same length")
    }

    func testDecodedChannelsKeepTheirOwnTones() throws {
        let mic = try tone(440, seconds: 4, to: "mic-001.wav"), them = try tone(1760, seconds: 4, to: "them-001.wav")
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(tracks: [[mic], [them]], to: target)
        var channels: [Int: [Int16]] = [:]
        let count = try AACMeetingAudio.decodeChunks(target, seconds: 1) { channel, _, samples in channels[channel, default: []] += samples }
        XCTAssertEqual(count, 2)
        for (channel, hz) in [(0, 440.0), (1, 1760.0)] {
            let samples = try XCTUnwrap(channels[channel])
            XCTAssertEqual(Double(samples.count), 4 * 16_000, accuracy: 1_600)
            // Count zero crossings in the middle second: two per cycle.
            let middle = Array(samples[16_000..<32_000])
            let crossings = zip(middle, middle.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
            XCTAssertEqual(Double(crossings) / 2, hz, accuracy: hz * 0.05, "channel \(channel) holds its own side")
            XCTAssertGreaterThan(rms(middle), 5_000)
        }
    }

    /// S3: a one-track file is mono and decodes to room chunks.
    func testAMonoFileDecodesToRoomChunks() throws {
        let room = try tone(440, seconds: 3, to: "room-001.wav")
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(tracks: [[room]], to: target)
        XCTAssertEqual(AACMeetingAudio().inspect(target)?.channels, 1)
        let out = dir.appendingPathComponent("decoded", isDirectory: true)
        try AACMeetingAudio.writeChunks(from: target, into: out)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), ["room-001.wav"])
    }

    /// The samples `MeetingProcessingMac` reads hold both sides of a stereo file.
    func testDecodeMixesBothChannelsOfAStereoFile() throws {
        let mic = try tone(440, seconds: 2, to: "mic-001.wav"), them = try tone(1760, seconds: 2, to: "them-001.wav")
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(tracks: [[mic], [them]], to: target)
        let samples = try AACMeetingAudio.decode(target)
        XCTAssertEqual(Double(samples.count), 2 * 16_000, accuracy: 1_600)
        let middle = Array(samples[8_000..<24_000])
        let power = (middle.reduce(0) { $0 + Double($1 * $1) } / Double(middle.count)).squareRoot()
        XCTAssertGreaterThan(power, 0.1, "both tones are in the mono samples, not only the left one")
    }

    func testInspectIsNilForAFileThatIsNotAudio() throws {
        let junk = dir.appendingPathComponent("audio.m4a")
        try Data("not audio".utf8).write(to: junk)
        XCTAssertNil(AACMeetingAudio().inspect(junk))
        XCTAssertNil(AACMeetingAudio().inspect(dir.appendingPathComponent("missing.m4a")))
    }

    /// Playback on the Mac and the iPhone (both use `centeredCopy`): a voice that is only in the left channel and one that is only in the
    /// right channel are both in the mono copy, so both ears hear both.
    func testTheMonoCopyForPlaybackHoldsTheLeftOnlyAndTheRightOnlyVoice() throws {
        let rate = 16_000
        func wav(_ name: String, silentFirst: Bool) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let tone = (0..<rate).map { Int16(sin(Double($0) * 2 * .pi * 440 / Double(rate)) * 10_000) }
            let silence = [Int16](repeating: 0, count: rate)
            try WAV.encode(silentFirst ? silence + tone : tone + silence).write(to: url)
            return url
        }
        // The microphone talks in the first second, the other side in the second.
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(tracks: [[try wav("mic-001.wav", silentFirst: false)], [try wav("them-001.wav", silentFirst: true)]], to: target)
        let copy = try XCTUnwrap(try AACMeetingAudio.centeredCopy(of: target))
        defer { try? FileManager.default.removeItem(at: copy) }
        let samples = try AACMeetingAudio.decode(copy)
        func level(_ part: ArraySlice<Float>) -> Double { (part.reduce(0) { $0 + Double($1 * $1) } / Double(part.count)).squareRoot() }
        XCTAssertEqual(AACMeetingAudio().inspect(copy)?.channels, 1, "one channel plays in both ears")
        XCTAssertEqual(Double(samples.count), 2 * Double(rate), accuracy: 1_600)
        XCTAssertGreaterThan(level(samples[2_000..<14_000]), 0.05, "the left-only voice is heard")
        XCTAssertGreaterThan(level(samples[18_000..<30_000]), 0.05, "the right-only voice is heard")
        XCTAssertEqual(AACMeetingAudio().inspect(target)?.channels, 2, "the file keeps its two channels")
    }

    func testAMonoFileNeedsNoCopyForPlayback() throws {
        let room = try tone(440, seconds: 1, to: "room-001.wav")
        let target = dir.appendingPathComponent("audio.m4a")
        try AACMeetingAudio().encode(tracks: [[room]], to: target)
        XCTAssertNil(try AACMeetingAudio.centeredCopy(of: target))
    }
}
