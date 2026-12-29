import XCTest
import IronPetKit
@testable import IronPetCore

/// A device on the other end of the audio exchange. It serves the files it has, stores what it is sent in the same way the Mac does, and
/// can drop the connection after a number of slices.
private final class FakePeer: MeetingAudioPeer, @unchecked Sendable {
    struct Dropped: Error {}

    private let lock = NSLock()
    var files: [String: Data] = [:]
    /// Where slices sent to this peer are stored, as the Mac stores them.
    let received: URL
    var knows: Set<String> = []
    /// Slices still allowed before the connection drops. Nil never drops.
    var allowance: Int?
    private(set) var bytesServed = 0
    private(set) var slicesReceived = 0

    init(received: URL) { self.received = received }

    private func spend() throws {
        try lock.withLock {
            if let left = allowance {
                guard left > 0 else { throw Dropped() }
                allowance = left - 1
            }
        }
    }

    func meetingAudio(ref: String, offset: Int64, length: Int) async throws -> MeetingAudioSlice? {
        guard let file = files[ref] else { return nil }
        try spend()
        let slice = file.dropFirst(Int(offset)).prefix(length)
        lock.withLock { bytesServed += slice.count }
        return MeetingAudioSlice(data: Data(slice), total: Int64(file.count))
    }

    func meetingAudioProgress(ref: String) async throws -> MeetingAudioProgress? {
        guard knows.contains(ref) else { return nil }
        return MeetingAudioReceiver.progress(received.appendingPathComponent("\(ref).m4a"))
    }

    func sendMeetingAudio(ref: String, offset: Int64, total: Int64, data: Data) async throws -> MeetingAudioProgress {
        try spend()
        lock.withLock { slicesReceived += 1 }
        return try MeetingAudioReceiver.receive(data, at: offset, total: total, into: received.appendingPathComponent("\(ref).m4a"))
    }
}

private final class FakeStorage: MeetingAudioStorage, @unchecked Sendable {
    let directory: URL
    var wantedItems: [MeetingAudioItem] = []
    var offeredItems: [MeetingAudioItem] = []
    private var pushed: Set<String> = []

    init(directory: URL) { self.directory = directory }

    func wanted() -> [MeetingAudioItem] { wantedItems.filter { !FileManager.default.fileExists(atPath: destination(ref: $0.ref).path) } }
    func offered() -> [MeetingAudioItem] { offeredItems }
    func destination(ref: String) -> URL { directory.appendingPathComponent("\(ref).m4a") }
    func file(ref: String) async throws -> URL? { destination(ref: ref) }
    func hasPushed(ref: String, peer: String) -> Bool { pushed.contains(ref + peer) }
    func markPushed(ref: String, peer: String) { pushed.insert(ref + peer) }
}

/// Sync step 7c (#764): meeting audio moves between devices in slices, after the records, and a transfer cut off goes on from the bytes
/// that arrived.
final class MeetingAudioSyncTests: XCTestCase {
    private var dir: URL!
    private let ref = "meeting_0123456789ab"
    private var audio: Data { Data((0..<(MeetingAudioSync.sliceBytes * 3 + 1234)).map { UInt8(truncatingIfNeeded: $0 &* 31) }) }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func parts(_ name: String) -> (FakeStorage, FakePeer) {
        let storage = FakeStorage(directory: dir.appendingPathComponent("\(name)-store", isDirectory: true))
        return (storage, FakePeer(received: dir.appendingPathComponent("\(name)-peer", isDirectory: true)))
    }

    func testAMeetingsAudioIsFetchedInSlicesAndStoredWhole() async throws {
        let (storage, peer) = parts("fetch")
        let source = audio
        peer.files[ref] = source
        storage.wantedItems = [MeetingAudioItem(ref: ref, startedAt: Date())]
        let report = try await MeetingAudioSync(storage: storage).run(peer: peer, peerNode: "node_peer")
        XCTAssertEqual(report.fetched, 1)
        XCTAssertEqual(report.bytesReceived, Int64(source.count), "every byte crossed once")
        XCTAssertEqual(try Data(contentsOf: storage.destination(ref: ref)), source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingAudioReceiver.part(of: storage.destination(ref: ref)).path), "no part file is left")
    }

    func testATransferCutOffHalfwayCompletesOnTheNextPassAndIsStoredOnce() async throws {
        let (storage, peer) = parts("cut")
        let source = audio
        peer.files[ref] = source
        storage.wantedItems = [MeetingAudioItem(ref: ref, startedAt: Date())]
        let sync = MeetingAudioSync(storage: storage)

        peer.allowance = 2
        do {
            _ = try await sync.run(peer: peer, peerNode: nil)
            XCTFail("the dropped connection should end the pass")
        } catch is FakePeer.Dropped {}
        let part = MeetingAudioReceiver.part(of: storage.destination(ref: ref))
        XCTAssertEqual(MeetingAudioReceiver.size(part), Int64(MeetingAudioSync.sliceBytes * 2), "the slices that arrived are kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.destination(ref: ref).path), "a half file is never the audio")

        peer.allowance = nil
        let second = try await sync.run(peer: peer, peerNode: nil)
        XCTAssertEqual(second.bytesReceived, Int64(source.count - MeetingAudioSync.sliceBytes * 2), "only the missing bytes are fetched")
        XCTAssertEqual(try Data(contentsOf: storage.destination(ref: ref)), source)
        XCTAssertEqual(peer.bytesServed, source.count, "nothing was sent twice")
        let stored = try FileManager.default.contentsOfDirectory(atPath: storage.directory.path)
        XCTAssertEqual(stored, ["\(ref).m4a"], "one file, no part, no duplicate")

        let third = try await sync.run(peer: peer, peerNode: nil)
        XCTAssertEqual(third.fetched, 0, "a meeting whose audio is here is not asked for again")
    }

    /// #1319: the Mac replaces its mixed recording with a stereo one while a device is half way through the old file. The part of
    /// the old file is dropped, so old and new bytes are never joined.
    func testAPartStartedForAFileIsDroppedWhenTheFilesSizeChanges() async throws {
        let (storage, peer) = parts("replaced")
        let old = audio
        peer.files[ref] = old
        storage.wantedItems = [MeetingAudioItem(ref: ref, startedAt: Date())]
        let sync = MeetingAudioSync(storage: storage)
        peer.allowance = 2
        do { _ = try await sync.run(peer: peer, peerNode: nil); XCTFail("the dropped connection should end the pass") } catch is FakePeer.Dropped {}
        XCTAssertEqual(MeetingAudioReceiver.size(MeetingAudioReceiver.part(of: storage.destination(ref: ref))), Int64(MeetingAudioSync.sliceBytes * 2))

        // The new file is longer, and its first bytes equal the old file's, so only its size tells the two apart.
        let new = old + Data((0..<MeetingAudioSync.sliceBytes).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        peer.files[ref] = new
        peer.allowance = nil
        let report = try await sync.run(peer: peer, peerNode: nil)
        XCTAssertEqual(try Data(contentsOf: storage.destination(ref: ref)), new, "the stored file is the new one, whole")
        XCTAssertEqual(report.bytesReceived, Int64(new.count), "all of the new file was fetched again")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.directory.path), ["\(ref).m4a"], "no part or size file is left")
    }

    /// The Mac receiving a push does the same: a slice for a file of another size starts over, and the sender is told what is held.
    func testTheReceiverStartsOverWhenAPushedFileChangesSize() throws {
        let target = dir.appendingPathComponent("pushed.m4a")
        let first = Data(repeating: 1, count: 100), second = Data(repeating: 2, count: 120)
        XCTAssertEqual(try MeetingAudioReceiver.receive(first.prefix(60), at: 0, total: 100, into: target).have, 60)
        XCTAssertThrowsError(try MeetingAudioReceiver.receive(second.dropFirst(60), at: 60, total: 120, into: target)) {
            XCTAssertEqual($0 as? MeetingAudioFailure, .gap(have: 0), "the old part is gone, so the sender goes on from 0")
        }
        XCTAssertEqual(try MeetingAudioReceiver.receive(second, at: 0, total: 120, into: target), MeetingAudioProgress(have: 120, complete: true))
        XCTAssertEqual(try Data(contentsOf: target), second)
    }

    func testTwoPassesForOneMeetingAtOnceStoreItOnce() async throws {
        let (storage, peer) = parts("race")
        peer.files[ref] = audio
        storage.wantedItems = [MeetingAudioItem(ref: ref, startedAt: Date())]
        let sync = MeetingAudioSync(storage: storage)
        async let one = sync.run(peer: peer, peerNode: nil)
        async let two = sync.run(peer: peer, peerNode: nil)
        let reports = try await [one, two]
        XCTAssertEqual(reports.map(\.fetched).reduce(0, +), 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.directory.path), ["\(ref).m4a"])
    }

    func testAMeetingThePeerHasNoAudioForYetIsReportedAndLeftAlone() async throws {
        let (storage, peer) = parts("absent")
        storage.wantedItems = [MeetingAudioItem(ref: ref, startedAt: Date())]
        let report = try await MeetingAudioSync(storage: storage).run(peer: peer, peerNode: nil)
        XCTAssertEqual(report.absent, 1)
        XCTAssertEqual(report.fetched, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.destination(ref: ref).path))
    }

    func testAudioOlderThanTheLimitIsSkipped() async throws {
        let (storage, peer) = parts("age")
        let old = "meeting_aaaaaaaaaaaa", fresh = "meeting_bbbbbbbbbbbb"
        peer.files = [old: audio, fresh: audio]
        let now = Date()
        storage.wantedItems = [MeetingAudioItem(ref: old, startedAt: now.addingTimeInterval(-40 * 86400)), MeetingAudioItem(ref: fresh, startedAt: now.addingTimeInterval(-86400))]
        let report = try await MeetingAudioSync(storage: storage, maxAge: 30 * 86400, now: { now }).run(peer: peer, peerNode: nil)
        XCTAssertEqual(report.fetched, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.destination(ref: fresh).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.destination(ref: old).path))
    }

    func testALimitReadAtEachPassReplacesTheFixedOne() async throws {
        let (storage, peer) = parts("limit")
        let old = "meeting_aaaaaaaaaaaa"
        peer.files = [old: audio]
        let now = Date()
        storage.wantedItems = [MeetingAudioItem(ref: old, startedAt: now.addingTimeInterval(-40 * 86400))]
        let sync = MeetingAudioSync(storage: storage, now: { now })
        sync.limit = { KeepRecordings.month.maxAge }
        let skipped = try await sync.run(peer: peer, peerNode: nil)
        XCTAssertEqual(skipped.fetched, 0, "a meeting older than the limit does not fetch audio this device does not have")
        XCTAssertEqual(skipped.absent, 0, "and the peer is not asked for it")
        XCTAssertEqual(peer.bytesServed, 0)
        sync.limit = { KeepRecordings.forever.maxAge }
        let fetched = try await sync.run(peer: peer, peerNode: nil)
        XCTAssertEqual(fetched.fetched, 1, "Forever fetches it")
    }

    func testAMeetingRecordedHereIsSentOnceAndAnInterruptedSendGoesOn() async throws {
        let (storage, peer) = parts("push")
        let source = audio
        try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        try source.write(to: storage.destination(ref: ref))
        storage.offeredItems = [MeetingAudioItem(ref: ref, startedAt: Date())]
        peer.knows = [ref]
        let sync = MeetingAudioSync(storage: storage)

        peer.allowance = 1
        do {
            _ = try await sync.run(peer: peer, peerNode: "node_peer")
            XCTFail("the dropped connection should end the pass")
        } catch is FakePeer.Dropped {}
        XCTAssertFalse(storage.hasPushed(ref: ref, peer: "node_peer"))

        peer.allowance = nil
        let report = try await sync.run(peer: peer, peerNode: "node_peer")
        XCTAssertEqual(report.sent, 1)
        XCTAssertEqual(report.bytesSent, Int64(source.count - MeetingAudioSync.sliceBytes), "the send goes on from the stored bytes")
        XCTAssertEqual(try Data(contentsOf: peer.received.appendingPathComponent("\(ref).m4a")), source)

        let before = peer.slicesReceived
        _ = try await sync.run(peer: peer, peerNode: "node_peer")
        XCTAssertEqual(peer.slicesReceived, before, "a meeting the peer holds is not sent again")
    }

    func testAMeetingThePeerDoesNotKnowYetIsNotSent() async throws {
        let (storage, peer) = parts("unknown")
        try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        try audio.write(to: storage.destination(ref: ref))
        storage.offeredItems = [MeetingAudioItem(ref: ref, startedAt: Date())]
        let report = try await MeetingAudioSync(storage: storage).run(peer: peer, peerNode: "node_peer")
        XCTAssertEqual(report.sent, 0)
        XCTAssertEqual(peer.slicesReceived, 0, "the records go first, so the Mac knows the meeting by the next pass")
    }

    func testTheReceiverRefusesASliceThatLeavesAGapAndIgnoresARepeat() throws {
        let target = dir.appendingPathComponent("recv/\(ref).m4a")
        let bytes = Data(repeating: 7, count: 100)
        XCTAssertThrowsError(try MeetingAudioReceiver.receive(bytes.prefix(10), at: 50, total: 100, into: target)) {
            XCTAssertEqual($0 as? MeetingAudioFailure, .gap(have: 0))
        }
        XCTAssertEqual(try MeetingAudioReceiver.receive(bytes.prefix(60), at: 0, total: 100, into: target), MeetingAudioProgress(have: 60, complete: false))
        XCTAssertEqual(try MeetingAudioReceiver.receive(bytes.prefix(60), at: 0, total: 100, into: target).have, 60, "a repeat after a lost answer adds nothing")
        XCTAssertEqual(try MeetingAudioReceiver.receive(bytes.dropFirst(40), at: 40, total: 100, into: target), MeetingAudioProgress(have: 100, complete: true))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertThrowsError(try MeetingAudioReceiver.receive(bytes, at: 0, total: MeetingAudioReceiver.maxBytes + 1, into: dir.appendingPathComponent("big.m4a")))
    }

    // MARK: The Mac's storage

    private final class StubEncoder: MeetingAudioEncoding, @unchecked Sendable {
        var encoded = 0
        func encode(groups: [[URL]], to destination: URL) throws {
            encoded += 1
            try Data("m4a:\(groups.count)".utf8).write(to: destination)
        }
    }

    func testTheMacMakesTheCompressedFileOnFirstRequestAndServesItInSlices() async throws {
        let folder = dir.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "\(ref)\n".write(to: folder.appendingPathComponent(MeetingIdentity.markerName), atomically: true, encoding: .utf8)
        for index in 1...2 {
            try WAV.encode([Int16](repeating: 500, count: 1600)).write(to: folder.appendingPathComponent(String(format: "mic-%03d.wav", index)))
            try WAV.encode([Int16](repeating: 500, count: 1600)).write(to: folder.appendingPathComponent(String(format: "them-%03d.wav", index)))
        }
        let encoder = StubEncoder()
        let audio = MacMeetingAudio(root: dir, log: nil, encoder: encoder)
        XCTAssertEqual(audio.offered().map(\.ref), [ref], "a recording with chunks is offered")
        XCTAssertEqual(audio.progress(ref: ref), MeetingAudioProgress(have: 0, complete: false))

        let slice = try await audio.slice(ref: ref, offset: 0, length: 4)
        XCTAssertEqual(slice, MeetingAudioSlice(data: Data("m4a:".utf8), total: 5), "two chunk numbers, each with both tracks mixed")
        _ = try await audio.slice(ref: ref, offset: 4, length: 4)
        XCTAssertEqual(encoder.encoded, 1, "the file is made once")
        XCTAssertEqual(audio.progress(ref: ref), MeetingAudioProgress(have: 5, complete: true))

        audio.activeFolder = folder
        XCTAssertTrue(audio.offered().isEmpty, "a meeting still being recorded is not offered")
        let unknown = try await audio.slice(ref: "meeting_ffffffffffff", offset: 0, length: 4)
        XCTAssertNil(unknown)
        XCTAssertNil(audio.progress(ref: "meeting_ffffffffffff"))
        XCTAssertNil(try audio.receive(ref: "../etc", offset: 0, total: 1, data: Data([1])), "an id that is not a meeting id names no folder")
    }

    func testTheMacTakesAMeetingsAudioFromADeviceThatRecordedIt() throws {
        let folder = dir.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "\(ref)\n".write(to: folder.appendingPathComponent(MeetingIdentity.markerName), atomically: true, encoding: .utf8)
        let audio = MacMeetingAudio(root: dir, log: nil, encoder: nil)
        let bytes = Data(repeating: 9, count: 20)
        XCTAssertEqual(try audio.receive(ref: ref, offset: 0, total: 20, data: bytes.prefix(8)), MeetingAudioProgress(have: 8, complete: false))
        XCTAssertEqual(try audio.receive(ref: ref, offset: 8, total: 20, data: bytes.dropFirst(8)), MeetingAudioProgress(have: 20, complete: true))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("audio.m4a")), bytes)
        XCTAssertNil(try audio.receive(ref: "meeting_ffffffffffff", offset: 0, total: 20, data: bytes), "records first: an unknown meeting gets nothing")
    }
}
