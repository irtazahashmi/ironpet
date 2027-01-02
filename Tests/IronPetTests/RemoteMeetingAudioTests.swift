import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore

private enum AudioFixture {
    /// Two tones, 16 kHz 16-bit mono, as a complete WAV.
    static func wav(seconds: Double) -> Data {
        WAV.encode((0..<Int(seconds * 16_000)).map { Int16(sin(Double($0) * 2 * .pi * ($0 < Int(seconds * 8_000) ? 220.0 : 330.0) / 16_000) * 8_000) })
    }

    /// One chunk of a recording, made once: every test writes the same 30 seconds many times, and the tone costs 480,000 sines to make.
    static let chunk: Data = wav(seconds: 30)
}

/// A connection that drops after a number of slices, in front of the real client.
private struct DroppingPeer: MeetingAudioPeer {
    struct Dropped: Error {}
    final class Budget: @unchecked Sendable { var slices: Int; init(_ slices: Int) { self.slices = slices } }
    let client: IronPetClient
    let budget: Budget

    private func spend() throws {
        guard budget.slices > 0 else { throw Dropped() }
        budget.slices -= 1
    }

    func meetingAudio(ref: String, offset: Int64, length: Int) async throws -> MeetingAudioSlice? {
        try spend()
        return try await client.meetingAudio(ref: ref, offset: offset, length: length)
    }

    func meetingAudioProgress(ref: String) async throws -> MeetingAudioProgress? { try await client.meetingAudioProgress(ref: ref) }

    func sendMeetingAudio(ref: String, offset: Int64, total: Int64, data: Data) async throws -> MeetingAudioProgress {
        try spend()
        return try await client.sendMeetingAudio(ref: ref, offset: offset, total: total, data: data)
    }
}

/// Sync step 7c (#764) over the real remote API: the phone's `IronPetClient` against a running Mac, with the real encoder.
@MainActor
final class RemoteMeetingAudioTests: XCTestCase {
    private var dir: URL!
    private var root: URL!
    private var h: RemoteServerHarness!
    private var client: IronPetClient!
    private let ref = "meeting_0123456789ab"
    /// Six minutes of a call, 23 MB of WAV, a tenth of an hour. The compressed form is about 1.4 MB, nearly three slices.
    private let chunks = 12
    private var seconds: Double { Double(chunks * 30) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-audio-\(UUID().uuidString)", isDirectory: true)
        root = dir.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MeetingLibrary(root: root)
        h = RemoteServerHarness(meetingLibrary: library)
        h.api.meetings.audio.encoder = AACMeetingAudio()
        try await h.start()
        let token = try await h.pairDevice().token
        client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: token)
    }

    override func tearDown() async throws {
        await h.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Three days before now, so the meeting is never older than the recordings limit (`keepRecordings`, 30 days). A fixed date
    /// stopped working when that limit passed it.
    private nonisolated static func recentMeeting(_ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = format
        return formatter.string(from: Date().addingTimeInterval(-3 * 86_400))
    }

    /// The folder of a meeting on the Mac, with its id.
    private func folder(_ name: String = RemoteMeetingAudioTests.recentMeeting("yyyy-MM-dd-HHmm")) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "\(ref)\n".write(to: folder.appendingPathComponent(MeetingIdentity.markerName), atomically: true, encoding: .utf8)
        return folder
    }

    private func writeCall(in folder: URL) throws {
        for index in 0..<chunks {
            try AudioFixture.chunk.write(to: folder.appendingPathComponent(String(format: "mic-%03d.wav", index)))
            try AudioFixture.chunk.write(to: folder.appendingPathComponent(String(format: "them-%03d.wav", index)))
        }
    }

    private func phone() -> (PhoneCacheDatabase, CachedMeetingStore, PhoneMeetingAudio) {
        let directory = dir.appendingPathComponent("phone", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = PhoneCacheDatabase(directory: directory)
        return (database, CachedMeetingStore(database: database), PhoneMeetingAudio(directory: directory.appendingPathComponent("audio"), database: database))
    }

    /// A meeting the phone knows from the records, recorded on `recorder`.
    private func syncedMeeting(_ store: CachedMeetingStore, recorder: String) {
        store.save(CachedMeeting(id: "synced-1", startedAt: Date(timeIntervalSince1970: 1_780_000_000), duration: seconds, lines: [], speakers: [],
                                recorder: recorder, ref: ref, syncedTranscript: "# Meeting"))
    }

    /// The Mac compresses a call when its audio is first asked for, which takes about 6 s here and over 15 s on a loaded machine, longer
    /// than the client's request timeout. This asks once with a longer timeout so the sync under test meets a Mac that has the file ready.
    private func askTheMacToCompress() async throws {
        var request = client.request("GET", APIPath.syncMeetingAudio(ref), query: [URLQueryItem(name: "offset", value: "0"), URLQueryItem(name: "length", value: "1")])
        request.timeoutInterval = 180
        _ = try await client.perform(request)
    }

    /// S1: a meeting recorded on the Mac reaches the phone compressed, well under the WAV size, and decodes there.
    func testAMacMeetingReachesThePhoneCompressedAndPlayable() async throws {
        let mac = try folder()
        try writeCall(in: mac)
        let wavBytes = try MeetingAudioChunks.groups(in: mac).flatMap { $0 }.reduce(0) { $0 + (try Data(contentsOf: $1)).count }
        let (_, store, audio) = phone()
        syncedMeeting(store, recorder: "node_mac")
        XCTAssertEqual(audio.wanted().map(\.ref), [ref], "the phone knows the meeting and lacks its audio")
        try await askTheMacToCompress()

        let report = try await MeetingAudioSync(storage: audio).run(peer: client, peerNode: "node_mac")
        XCTAssertEqual(report.fetched, 1)
        let stored = try XCTUnwrap(MeetingAudioReceiver.size(audio.url(ref: ref)))
        XCTAssertEqual(report.bytesReceived, stored, "the bytes that crossed are the stored size")
        XCTAssertLessThan(Double(stored), Double(wavBytes) * 0.1, "\(stored) bytes stored against \(wavBytes) of WAV")
        XCTAssertGreaterThan(report.bytesReceived, Int64(MeetingAudioSync.sliceBytes) * 2, "a transfer of several slices")
        XCTAssertTrue(audio.wanted().isEmpty)
        let samples = try AACMeetingAudio.decode(audio.url(ref: ref))
        XCTAssertEqual(Double(samples.count), seconds * 16_000, accuracy: 0.02 * seconds * 16_000)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("audio.m4a")), try Data(contentsOf: audio.url(ref: ref)), "the Mac keeps the file it made")
        XCTAssertEqual(try MeetingAudioChunks.groups(in: mac).count, chunks, "the WAV chunks stay on the recording Mac")
    }

    /// S4: the connection drops after two slices. The next pass fetches the rest and the audio is stored once.
    func testACutOffTransferCompletesOnTheNextSyncAndIsStoredOnce() async throws {
        let mac = try folder()
        try writeCall(in: mac)
        let (_, store, audio) = phone()
        syncedMeeting(store, recorder: "node_mac")
        let sync = MeetingAudioSync(storage: audio)
        try await askTheMacToCompress()

        do {
            _ = try await sync.run(peer: DroppingPeer(client: client, budget: .init(2)), peerNode: nil)
            XCTFail("the dropped connection should end the pass")
        } catch is DroppingPeer.Dropped {}
        let part = MeetingAudioReceiver.part(of: audio.url(ref: ref))
        XCTAssertEqual(MeetingAudioReceiver.size(part), Int64(MeetingAudioSync.sliceBytes) * 2)
        XCTAssertFalse(audio.hasAudio(ref: ref))

        let second = try await sync.run(peer: client, peerNode: nil)
        XCTAssertEqual(second.fetched, 1)
        let total = try XCTUnwrap(MeetingAudioReceiver.size(mac.appendingPathComponent("audio.m4a")))
        XCTAssertEqual(second.bytesReceived, total - Int64(MeetingAudioSync.sliceBytes) * 2, "only the rest crossed")
        XCTAssertEqual(try Data(contentsOf: audio.url(ref: ref)), try Data(contentsOf: mac.appendingPathComponent("audio.m4a")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: audio.url(ref: ref).deletingLastPathComponent().path).filter { $0.hasPrefix(ref) }, ["\(ref).m4a"])
    }

    /// S2: a meeting recorded on the phone is compressed there and sent to the Mac, which then plays it.
    func testAPhoneMeetingReachesTheMac() async throws {
        let (database, store, audio) = phone()
        let recording = dir.appendingPathComponent("chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        var chunkFiles: [URL] = []
        for index in 0..<chunks {
            let url = recording.appendingPathComponent(String(format: "chunk-%06d.wav", index))
            try AudioFixture.chunk.write(to: url)
            chunkFiles.append(url)
        }
        store.save(CachedMeeting(id: "phone-1", startedAt: Date(timeIntervalSince1970: 1_780_000_000), duration: seconds, lines: [], speakers: [], ref: ref))
        let phoneNode = try XCTUnwrap(database.nodeID)
        XCTAssertEqual(store.meetings().first?.recorder, phoneNode)
        try audio.keep(ref: ref, chunks: chunkFiles, using: AACMeetingAudio())
        XCTAssertEqual(audio.offered().map(\.ref), [ref])

        let sync = MeetingAudioSync(storage: audio)
        // The Mac has not got the meeting's record yet: nothing is sent.
        let early = try await sync.run(peer: client, peerNode: "node_mac")
        XCTAssertEqual(early.sent, 0)

        let mac = try folder()
        let report = try await sync.run(peer: client, peerNode: "node_mac")
        XCTAssertEqual(report.sent, 1)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("audio.m4a")), try Data(contentsOf: audio.url(ref: ref)))
        XCTAssertTrue(audio.hasPushed(ref: ref, peer: "node_mac"))
        let again = try await sync.run(peer: client, peerNode: "node_mac")
        XCTAssertEqual(again.bytesSent, 0)

        await h.api.meetings.reloaded()
        let record = try XCTUnwrap(h.api.meetings.meetings.first)
        XCTAssertTrue(record.hasCompressedAudio)
        XCTAssertEqual(h.api.meetings.audioState(record), .ready, "the Mac's player has a file to play")
        XCTAssertEqual(try AACMeetingAudio.decode(record.audioURL).count / 16_000, Int(seconds), accuracy: 12)
    }

    /// S3: a meeting recorded elsewhere whose audio has not come shows that, with the device's name.
    func testAMeetingWhoseAudioHasNotComeSaysWhichDeviceHasIt() async throws {
        let mac = try folder()
        try "# Meeting \(Self.recentMeeting("yyyy-MM-dd HH:mm")) (Room)\n".write(to: mac.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        await h.api.meetings.reloaded()
        var record = try XCTUnwrap(h.api.meetings.meetings.first)
        XCTAssertEqual(h.api.meetings.audioState(record), .none, "a meeting with no audio that was recorded here has nothing to wait for")
        record.recordedElsewhere = true
        record.device = ChatDeviceLabel(name: "Aleksandar's iPhone", symbol: "iphone")
        XCTAssertEqual(h.api.meetings.audioState(record), .waiting(device: "Aleksandar's iPhone"))
    }

    func testTheAudioRoutesNeedAPairedDeviceAndCheckTheirQuery() async throws {
        _ = try folder()
        let anonymous = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: nil)
        do {
            _ = try await anonymous.meetingAudioProgress(ref: ref)
            XCTFail("an unpaired caller got the state")
        } catch ClientError.api(let status, _, _) { XCTAssertEqual(status, 401) }
        let unknown = try await client.meetingAudioProgress(ref: "meeting_ffffffffffff")
        XCTAssertNil(unknown, "an unknown meeting is a 404, which the client reads as nil")
        let none = try await client.meetingAudio(ref: ref, offset: 0, length: 10)
        XCTAssertNil(none, "a meeting with no audio and no chunks is a 404")
        do {
            _ = try await client.sendMeetingAudio(ref: ref, offset: 5, total: 10, data: Data(count: 5))
            XCTFail("a slice past the stored end was taken")
        } catch ClientError.api(let status, let code, _) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(code, "conflict")
        }
    }
}
