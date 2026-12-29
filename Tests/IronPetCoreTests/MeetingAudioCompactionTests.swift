import XCTest
import IronPetKit
@testable import IronPetCore

/// What the clean-up sees of a compressed file, and what an encode does, without AVFoundation: the real codec is tested in `IronPetKitTests`.
private final class FakeEncoder: MeetingAudioEncoding, @unchecked Sendable {
    private let lock = NSLock()
    /// What `inspect` answers for the current `audio.m4a`.
    var info: MeetingAudioInfo?
    /// What `inspect` answers after a successful encode.
    var afterEncode: MeetingAudioInfo?
    var failEncode = false
    /// For each encode: the tracks it got and whether every chunk file was still there when it ran.
    private(set) var encodes: [(tracks: [[String]], chunksPresent: Bool)] = []

    func encode(groups: [[URL]], to destination: URL) throws { throw CocoaError(.featureUnsupported) }

    func encode(tracks: [[URL]], to destination: URL) throws {
        let present = tracks.flatMap { $0 }.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        lock.withLock { encodes.append((tracks.map { $0.map(\.lastPathComponent) }, present)) }
        if failEncode { throw CocoaError(.fileWriteUnknown) }
        try Data("new".utf8).write(to: destination)
        info = afterEncode
    }

    func inspect(_ file: URL) -> MeetingAudioInfo? { FileManager.default.fileExists(atPath: file.path) ? info : nil }
}

/// #1319: a finished meeting keeps `audio.m4a` and loses its WAV chunks, and only when the compressed file is checked first.
final class MeetingAudioCompactionTests: XCTestCase {
    private var root: URL!
    private var folder: URL!
    private let finished = "# Meeting 2026-12-01 10:30 (Zoom)\n[10:30:01] Me: hello\n[10:30:05] Them: hi\n"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("compaction-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// Made-up chunks of silence: `seconds` of audio for each name.
    private func chunks(_ names: [String], seconds: Int = 3, in directory: URL? = nil) throws {
        for name in names {
            try WAV.encode([Int16](repeating: 0, count: seconds * WAV.sampleRate)).write(to: (directory ?? folder).appendingPathComponent(name))
        }
    }

    private func call(transcript: String? = nil) throws {
        try chunks(["mic-001.wav", "mic-002.wav", "them-001.wav", "them-002.wav"])
        try (transcript ?? finished).write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
    }

    private func names(_ directory: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (directory ?? folder).path)) ?? []).sorted()
    }

    private func encoder(afterEncode: MeetingAudioInfo? = MeetingAudioInfo(channels: 2, seconds: 6)) -> FakeEncoder {
        let encoder = FakeEncoder()
        encoder.afterEncode = afterEncode
        return encoder
    }

    @discardableResult
    private func run(_ encoder: FakeEncoder, busy: @escaping (URL) -> Bool = { _ in false }, now: Date = Date()) -> [URL] {
        MeetingAudioCompaction.run(root: root, encoder: encoder, isBusy: busy, now: now)
    }

    // MARK: S1

    func testAFinishedCallKeepsOneFileAndLosesItsChunks() throws {
        try call()
        let fake = encoder()
        XCTAssertEqual(run(fake).map(\.lastPathComponent), ["2026-12-01-1030"])
        XCTAssertEqual(names(), ["audio.m4a", "transcript.md"])
        XCTAssertEqual(fake.encodes.count, 1)
        XCTAssertEqual(fake.encodes[0].tracks, [["mic-001.wav", "mic-002.wav"], ["them-001.wav", "them-002.wav"]], "one channel for each track, in order")
        XCTAssertTrue(fake.encodes[0].chunksPresent, "the chunks were there when the file was made")
    }

    func testARoomAndAMicrophoneOnlyRecordingAreMono() throws {
        try chunks(["room-001.wav", "room-002.wav"])
        try finished.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        let other = root.appendingPathComponent("2026-12-01-1100", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try chunks(["mic-001.wav"], in: other)
        try finished.write(to: other.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        let fake = encoder(afterEncode: MeetingAudioInfo(channels: 1, seconds: 6))
        run(fake)
        XCTAssertEqual(fake.encodes.map(\.tracks), [[["room-001.wav", "room-002.wav"]], [["mic-001.wav"]]], "folders in name order")
        XCTAssertEqual(names(), ["audio.m4a", "transcript.md"])
        XCTAssertEqual(names(other), ["audio.m4a", "transcript.md"])
    }

    func testAFileThatIsAlreadyRightIsNotEncodedAgain() throws {
        try call()
        try Data("old".utf8).write(to: folder.appendingPathComponent("audio.m4a"))
        let fake = encoder()
        fake.info = MeetingAudioInfo(channels: 2, seconds: 6)
        run(fake)
        XCTAssertTrue(fake.encodes.isEmpty)
        XCTAssertEqual(names(), ["audio.m4a", "transcript.md"])
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("audio.m4a")), "old")
    }

    // MARK: S4

    func testNothingIsDeletedWithoutAFinishedTranscript() throws {
        let cases: [(String, String?)] = [
            ("missing", nil),
            ("no speech lines", "# Meeting 2026-12-01 10:30 (Zoom)\n"),
            ("a chunk was not transcribed", finished + "[10:31:00–10:31:30] (not transcribed: the service failed)\n"),
        ]
        for (name, text) in cases {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try chunks(["mic-001.wav", "them-001.wav"])
            if let text { try text.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8) }
            let fake = encoder()
            XCTAssertTrue(run(fake).isEmpty, name)
            XCTAssertTrue(fake.encodes.isEmpty, name)
            XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }, ["mic-001.wav", "them-001.wav"], name)
            XCTAssertFalse(names().contains("audio.m4a"), name)
        }
    }

    func testNothingIsDeletedWhenTheCompressedFileFailsItsCheck() throws {
        let bad: [(String, MeetingAudioInfo?)] = [
            ("unreadable", nil),
            ("one channel for a call", MeetingAudioInfo(channels: 1, seconds: 6)),
            ("shorter than the recording", MeetingAudioInfo(channels: 2, seconds: 5.8)),
        ]
        for (name, info) in bad {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try call()
            let fake = encoder(afterEncode: info)
            XCTAssertTrue(run(fake).isEmpty, name)
            XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }.count, 4, "\(name): every chunk stays")
        }
    }

    func testAnEncodeThatFailsLeavesTheChunksAndNoFile() throws {
        try call()
        let fake = encoder()
        fake.failEncode = true
        XCTAssertTrue(run(fake).isEmpty)
        XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }.count, 4)
        XCTAssertFalse(names().contains("audio.m4a"))
    }

    func testALengthWithinATenthOfASecondPasses() throws {
        try call()
        let fake = encoder(afterEncode: MeetingAudioInfo(channels: 2, seconds: 5.95))
        XCTAssertEqual(run(fake).count, 1)
    }

    func testAnEncoderThatCannotCheckItsFileNeverDeletes() throws {
        struct Plain: MeetingAudioEncoding {
            func encode(groups: [[URL]], to destination: URL) throws {}
        }
        try call()
        XCTAssertTrue(MeetingAudioCompaction.run(root: root, encoder: Plain(), isBusy: { _ in false }).isEmpty)
        XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }.count, 4)
    }

    // MARK: S5

    func testAMixedFileOfACallIsReplacedByAStereoOneBeforeAnyChunkGoes() throws {
        try call()
        try Data("mixed".utf8).write(to: folder.appendingPathComponent("audio.m4a"))
        let fake = encoder()
        fake.info = MeetingAudioInfo(channels: 1, seconds: 6)
        run(fake)
        XCTAssertEqual(fake.encodes.count, 1)
        XCTAssertTrue(fake.encodes[0].chunksPresent, "the chunks went only after the encode")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("audio.m4a")), "new")
        XCTAssertEqual(names(), ["audio.m4a", "transcript.md"])
    }

    // MARK: S6

    func testAnEncodeThatStopsHalfWayKeepsTheOldFileAndEveryChunkAndTheNextRunFinishes() throws {
        try call()
        try Data("mixed".utf8).write(to: folder.appendingPathComponent("audio.m4a"))
        let fake = encoder()
        fake.info = MeetingAudioInfo(channels: 1, seconds: 6)
        fake.failEncode = true
        XCTAssertTrue(run(fake).isEmpty)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("audio.m4a")), "mixed", "the old file is whole")
        XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }.count, 4)

        fake.failEncode = false
        XCTAssertEqual(run(fake).count, 1)
        XCTAssertEqual(names(), ["audio.m4a", "transcript.md"])
    }

    func testALeftoverTemporaryFileIsRemovedOnceItIsOldAndAFreshOneIsLeftAlone() throws {
        try call()
        let stale = folder.appendingPathComponent(".audio.m4a.\(UUID().uuidString)"), fresh = folder.appendingPathComponent(".audio.m4a.\(UUID().uuidString)")
        for url in [stale, fresh] { try Data("half".utf8).write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: stale.path)
        run(encoder())
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "an encode that runs now keeps its file")
    }

    // MARK: S7

    func testAFolderThatIsBusyKeepsItsChunksAndTheNextRunTakesIt() throws {
        try call()
        let fake = encoder()
        XCTAssertTrue(run(fake, busy: { $0.lastPathComponent == "2026-12-01-1030" }).isEmpty)
        XCTAssertTrue(fake.encodes.isEmpty, "a busy folder is not even encoded")
        XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }.count, 4)
        XCTAssertEqual(run(fake).count, 1, "the next run handles it")
    }

    func testAFolderThatBecomesBusyDuringTheEncodeKeepsItsChunks() throws {
        try call()
        let fake = encoder()
        var asked = 0
        let kept = run(fake, busy: { _ in asked += 1; return asked > 1 })
        XCTAssertTrue(kept.isEmpty, "asked again just before the delete")
        XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }.count, 4)
    }

    func testAFolderWithOtherFilesOrAnUnknownMixOfTracksIsLeftAlone() throws {
        try chunks(["room-001.wav", "mic-001.wav"])
        try finished.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        let fake = encoder()
        XCTAssertTrue(run(fake).isEmpty)
        XCTAssertTrue(fake.encodes.isEmpty)
        XCTAssertEqual(names().filter { $0.hasSuffix(".wav") }.count, 2)
    }
}

/// Holds a decode open until the test lets it go, so an import is in flight while the clean-up runs.
private final class HeldTranscoder: AudioTranscoder, @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    var isSupported: Bool { true }
    func wav(from file: URL, maxSeconds: Double) throws -> Data? { nil }
    func duration(of file: URL) -> Double? { 3 }
    func stream(from file: URL, body: ([Int16]) throws -> Void) throws -> Bool {
        started.signal()
        release.wait()
        return false
    }
}

/// The wiring in `MeetingsAPI`: one background run, skipping what is recording, being rebuilt, imported or processed (S7).
@MainActor
final class MeetingsAPICompactionTests: XCTestCase {
    private var root: URL!
    private var folder: URL!
    private var api: MeetingsAPI!
    private var fake: FakeEncoder!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("compaction-api-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["mic-001.wav", "them-001.wav"] {
            try WAV.encode([Int16](repeating: 0, count: 3 * WAV.sampleRate)).write(to: folder.appendingPathComponent(name))
        }
        try "# Meeting 2026-12-01 10:30 (Zoom)\n[10:30:01] Me: hello\n".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        api = MeetingsAPI(recorder: UnsupportedMeetingRecorder(), library: MeetingLibrary(root: root))
        fake = FakeEncoder()
        fake.afterEncode = MeetingAudioInfo(channels: 2, seconds: 3)
        api.audio.encoder = fake
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func wavs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".wav") }
    }

    private func compactsNow() async -> Bool {
        await api.compactAudio()?.value
        return wavs().isEmpty
    }

    func testWithoutAnEncoderNothingRuns() async {
        api.audio.encoder = nil
        XCTAssertNil(api.compactAudio())
    }

    func testTheMeetingBeingRecordedIsLeftAloneThenCompacted() async throws {
        api.audio.activeFolder = folder
        let kept = await compactsNow()
        XCTAssertFalse(kept)
        XCTAssertTrue(fake.encodes.isEmpty)
        api.audio.activeFolder = nil
        let done = await compactsNow()
        XCTAssertTrue(done)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["audio.m4a", "transcript.md"])
    }

    func testAMeetingBeingRegeneratedKeepsItsChunksUntilItEnds() async throws {
        api.regenerator.loadPreview(active: folder.lastPathComponent, .reading)
        let kept = await compactsNow()
        XCTAssertFalse(kept)
        XCTAssertTrue(fake.encodes.isEmpty)
        api.regenerator.clearPreview()
        let done = await compactsNow()
        XCTAssertTrue(done)
    }

    func testAnImportInFlightKeepsEveryFolderUntilItEnds() async throws {
        let file = root.deletingLastPathComponent().appendingPathComponent("held-\(UUID().uuidString).m4a")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let transcoder = HeldTranscoder()
        api.importer.transcoder = transcoder
        let importing = Task { try? await api.importer.importAudio(file: file) }
        await Task.detached { transcoder.started.wait() }.value
        XCTAssertTrue(api.importer.isImporting)
        let kept = await compactsNow()
        XCTAssertFalse(kept, "the clean-up skips every folder while an import runs")
        XCTAssertTrue(fake.encodes.isEmpty)
        transcoder.release.signal()
        await importing.value
        XCTAssertFalse(api.importer.isImporting)
        // The end of the import starts a run by itself.
        for _ in 0..<100 where !wavs().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(wavs().isEmpty, "the next run handles it")
    }

    func testAProcessingJobInFlightKeepsEveryFolderUntilItEnds() async throws {
        api.isProcessing = true
        let kept = await compactsNow()
        XCTAssertFalse(kept)
        XCTAssertTrue(fake.encodes.isEmpty)
        api.isProcessing = false
        // The end of the pass starts a run by itself.
        for _ in 0..<100 where !wavs().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(wavs().isEmpty)
    }
}
