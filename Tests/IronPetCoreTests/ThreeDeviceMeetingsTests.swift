#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// A device's audio store seen from the other end of the audio exchange: the Mac's folder store or the phone's one-file-per-meeting store.
private struct StoragePeer: MeetingAudioPeer {
    let storage: any MeetingAudioStorage

    func meetingAudio(ref: String, offset: Int64, length: Int) async throws -> MeetingAudioSlice? {
        guard let url = try await storage.file(ref: ref), let data = try? Data(contentsOf: url) else { return nil }
        return MeetingAudioSlice(data: Data(data.dropFirst(Int(offset)).prefix(length)), total: Int64(data.count))
    }

    func meetingAudioProgress(ref: String) async throws -> MeetingAudioProgress? {
        MeetingAudioReceiver.progress(storage.destination(ref: ref))
    }

    func sendMeetingAudio(ref: String, offset: Int64, total: Int64, data: Data) async throws -> MeetingAudioProgress {
        try MeetingAudioReceiver.receive(data, at: offset, total: total, into: storage.destination(ref: ref))
    }
}

/// Counts what each device processed.
private final class Runs: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Sync step 7f (#767): the step 7 scenarios across three devices. Studio (the job host) and Laptop are Macs, and Laptop is paired with
/// Studio only. Ada's iPhone is paired with Studio only too, so everything Laptop gets from the phone and everything the phone gets from
/// Laptop passes through Studio, as it does with real pairings. Each device keeps its own database and files, and a sync hop is the page
/// one device sends and the other applies, the way the sync loops do.
@MainActor
final class ThreeDeviceMeetingsTests: XCTestCase {
    private var dir: URL!

    private struct Mac {
        let name: String
        let database: Database
        let log: SyncFiles
        let root: URL
        let voices: VoiceStore
        let voiceSync: SyncVoices
        var node: String { NodeIdentity.nodeID(in: database) ?? "" }
        var audio: MacMeetingAudio { MacMeetingAudio(root: root, log: log, encoder: Encoder()) }
    }

    private final class Encoder: MeetingAudioEncoding, @unchecked Sendable {
        func encode(groups: [[URL]], to destination: URL) throws { try Data("m4a:\(groups.count)".utf8).write(to: destination) }
    }

    private var studio: Mac!
    private var laptop: Mac!
    private var phone: StandaloneDatabase!
    private var phoneAudio: PhoneMeetingAudio!
    private var phoneVoices: StandaloneVoices!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("three-device-meetings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        studio = try mac("studio")
        laptop = try mac("laptop")
        let phoneDirectory = dir.appendingPathComponent("phone", isDirectory: true)
        try FileManager.default.createDirectory(at: phoneDirectory, withIntermediateDirectories: true)
        phone = StandaloneDatabase(directory: phoneDirectory)
        phoneAudio = PhoneMeetingAudio(directory: phoneDirectory.appendingPathComponent("audio", isDirectory: true), database: phone)
        let key = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
        phoneVoices = StandaloneVoices(database: phone, url: phoneDirectory.appendingPathComponent("standalone-voices.enc"), key: { key })
        // Studio is the job host, and both other devices know it.
        let studioNode = studio.node
        try studio.database.write { try JobHost.record($0, node: studioNode) }
        try hop(studio, to: laptop)
        try hop(studio, to: phone)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func mac(_ name: String) throws -> Mac {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let root = dir.appendingPathComponent("\(name)/meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = SymmetricKey(size: .bits256)
        let store = VoiceStore(url: dir.appendingPathComponent("\(name)-voices.enc"), key: { key }, modelId: VoiceStore.currentModelId)
        return Mac(name: name, database: database, log: SyncFiles(database: database), root: root, voices: store,
                   voiceSync: SyncVoices(database: database, store: store))
    }

    private func page(_ database: Database) throws -> [Change] { try database.read { try SyncExchange.page($0, since: [:], limit: 5000).changes } }

    private func hop(_ from: Mac, to: Mac) throws {
        let batch = try page(from.database)
        try to.database.write { try SyncLog.apply($0, batch, now: t0) }
        SyncedMeetings.apply(root: to.root, log: to.log, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    private func hop(_ from: Mac, to phone: StandaloneDatabase) throws { try phone.apply(try page(from.database), now: t0) }

    private func hop(_ phone: StandaloneDatabase, to: Mac) throws {
        let batch = try phone.database.read { try SyncExchange.page($0, since: [:], limit: 5000).changes }
        try to.database.write { try SyncLog.apply($0, batch, now: t0) }
        SyncedMeetings.apply(root: to.root, log: to.log, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    /// Every device sees every change: phone and Laptop through Studio, as the sync loops carry them.
    private func settle() throws {
        for _ in 0..<2 {
            try hop(phone, to: studio); try hop(laptop, to: studio)
            try hop(studio, to: phone); try hop(studio, to: laptop)
        }
    }

    private static let transcript = "# Meeting 2026-12-01 10:30 (Zoom)\n[10:30:05] Me: Shall we ship on Friday?\n[10:31:40] Them: Yes.\n"

    /// A meeting recorded on `mac`, logged as the app logs it. `started` sets the folder's name, so the meeting's age.
    @discardableResult
    private func record(on mac: Mac, started: Date? = nil, title: String? = nil, processed: Bool = true) throws -> URL {
        let folder = mac.root.appendingPathComponent(MeetingTranscript.folderName(started ?? t0), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if processed {
            try Self.transcript.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
            try "- Ship on Friday.\n".write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        }
        if let title { try MeetingSuggestions.setTitle(title, in: folder) }
        for track in ["mic", "them"] { try WAV.encode([Int16](repeating: 800, count: WAV.sampleRate * 5)).write(to: folder.appendingPathComponent("\(track)-001.wav")) }
        mac.log.meeting(folder)
        return folder
    }

    private func ref(_ folder: URL) throws -> String { try XCTUnwrap(MeetingIdentity.storedRef(folder: folder)) }

    private func phoneMeeting(id: String, startedAt: Date? = nil, processed: Bool = false) -> LocalMeeting {
        LocalMeeting(id: id, startedAt: startedAt ?? t0, duration: 125,
                     lines: processed ? [.init(start: 0, speakerID: 1, speaker: "Speaker 1", text: "Ship it.")] : [],
                     speakers: processed ? [.init(id: 1, seconds: 30, centroid: [0.5])] : [], summary: processed ? "Ship on Friday." : nil)
    }

    private func embedding(_ axis: Int, tilt: Float = 0) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[axis] = 1
        vector[(axis + 1) % 256] = tilt
        return vector
    }

    // MARK: S1 (#762), meeting records with their recording device

    func testMeetingsShowOnEveryDeviceWithTheDeviceThatRecordedThem() async throws {
        let macFolder = try record(on: studio, title: "Friday release")
        let phoneStore = LocalMeetingStore(database: phone)
        phoneStore.save(phoneMeeting(id: "rec-1", startedAt: t0.addingTimeInterval(86_400), processed: true))
        try settle()

        let macRef = try ref(macFolder)
        let onPhone = try XCTUnwrap(phoneStore.meetings().first { $0.ref == macRef })
        XCTAssertEqual(onPhone.recorder, studio.node, "the phone shows Studio as the recording device")
        XCTAssertEqual(onPhone.title, "Friday release")
        XCTAssertEqual(onPhone.transcript, Self.transcript)
        XCTAssertEqual(laptop.log.meetingRecorders()[macRef], studio.node, "Laptop, paired to Studio only, gets it through Studio")

        let phoneRef = try XCTUnwrap(phoneStore.meetings().first { $0.id == "rec-1" }?.ref)
        XCTAssertEqual(studio.log.meetingRecorders()[phoneRef], phone.nodeID)
        XCTAssertEqual(laptop.log.meetingRecorders()[phoneRef], phone.nodeID, "a phone meeting reaches Laptop as the phone's")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: laptop.root.path).count, 2, "one folder per meeting")
        let laptopOwn = try changes(laptop).filter { $0.nodeID == laptop.node && $0.recordType == SyncLog.meeting }
        XCTAssertEqual(laptopOwn, [], "Laptop logs nothing for meetings it only received")
    }

    private func changes(_ mac: Mac) throws -> [Change] { try mac.database.read { try SyncLog.changes($0) } }

    // MARK: S1 (#764), compressed audio both ways and "not synced yet"

    func testAudioTravelsBothWaysAndAMeetingNotSyncedYetIsLeftAlone() async throws {
        // A Mac meeting: Laptop fetches the compressed file from Studio, then the phone does.
        let macFolder = try record(on: studio)
        let macRef = try ref(macFolder)
        let phoneStore = LocalMeetingStore(database: phone)
        phoneStore.save(phoneMeeting(id: "rec-1", processed: true))
        try settle()
        let phoneRef = try XCTUnwrap(phoneStore.meetings().first { $0.id == "rec-1" }?.ref)

        let laptopAudio = laptop.audio
        let beforeAnyAudio = try await MeetingAudioSync(storage: laptopAudio).run(peer: StoragePeer(storage: studio.audio), peerNode: studio.node)
        XCTAssertEqual(beforeAnyAudio.fetched, 1, "the Mac meeting's audio was made on first request and fetched")
        XCTAssertEqual(beforeAnyAudio.absent, 1, "the phone's meeting audio has not reached Studio yet, so Laptop is told it is not synced")
        XCTAssertTrue(laptop.audio.progress(ref: macRef)?.complete ?? false)
        XCTAssertNil(laptop.audio.progress(ref: phoneRef).flatMap { $0.complete ? $0 : nil }, "nothing partial is taken for the phone's meeting")

        let phoneSync = try await MeetingAudioSync(storage: phoneAudio).run(peer: StoragePeer(storage: studio.audio), peerNode: studio.node)
        XCTAssertEqual(phoneSync.fetched, 1, "the phone fetches the Mac meeting's compressed audio")
        XCTAssertTrue(phoneAudio.hasAudio(ref: macRef))
        XCTAssertEqual(try Data(contentsOf: phoneAudio.url(ref: macRef)), try Data(contentsOf: laptop.audio.destination(ref: macRef)), "the same bytes on both")

        // The phone records: its audio goes to Studio, then Laptop gets it from Studio.
        try FileManager.default.createDirectory(at: phoneAudio.url(ref: phoneRef).deletingLastPathComponent(), withIntermediateDirectories: true)
        let recorded = Data((0..<(MeetingAudioSync.sliceBytes + 500)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try recorded.write(to: phoneAudio.url(ref: phoneRef))
        let pushed = try await MeetingAudioSync(storage: phoneAudio).run(peer: StoragePeer(storage: studio.audio), peerNode: studio.node)
        XCTAssertEqual(pushed.sent, 1, "the phone sends its recording to Studio")
        let fetchedByLaptop = try await MeetingAudioSync(storage: laptop.audio).run(peer: StoragePeer(storage: studio.audio), peerNode: studio.node)
        XCTAssertEqual(fetchedByLaptop.fetched, 1)
        XCTAssertEqual(try Data(contentsOf: laptop.audio.destination(ref: phoneRef)), recorded, "Laptop holds the phone's recording bit for bit")
        let again = try await MeetingAudioSync(storage: laptop.audio).run(peer: StoragePeer(storage: studio.audio), peerNode: studio.node)
        XCTAssertEqual(again.fetched + again.absent, 0, "a meeting whose audio is here is not asked for again")
    }

    // MARK: S1 (#763), speaker voices synced and used on the phone

    func testAVoiceNamedOnALaptopLabelsThatPersonOnThePhoneAndTheOtherWayRound() async throws {
        let ana = try XCTUnwrap(laptop.voices.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))
        phoneVoices.store.enroll(name: "Ben", embedding: embedding(7), seconds: 12, now: t0)
        try settle()

        XCTAssertEqual(studio.voices.voices().map(\.name).sorted(), ["Ana", "Ben"], "Studio holds both")
        XCTAssertEqual(laptop.voices.voices().map(\.name).sorted(), ["Ana", "Ben"])
        let onPhone = try XCTUnwrap(phoneVoices.store.voices().first { $0.name == "Ana" })
        XCTAssertEqual(onPhone.id, ana.id)
        XCTAssertEqual(onPhone.centroid, ana.centroid, "the voiceprint arrives bit for bit, through Studio")

        // The phone transcribes a meeting where someone close to Ana's voiceprint speaks.
        var table = MeetingSpeakerTable()
        let speaker = ChunkSpeaker(localId: "x", embedding: embedding(3, tilt: 0.05), turns: [0...10])
        let assigned = table.link(ChunkDiarization(speakers: [speaker]), chunkURL: dir, store: phoneVoices.store.candidates)
        XCTAssertEqual(table.speaker(try XCTUnwrap(assigned["x"]))?.displayName, "Ana")
        guard case .known(_, let name, _) = SpeakerMatcher.match(embedding(7, tilt: 0.02), against: laptop.voices.candidates) else {
            return XCTFail("Laptop should recognise Ben, named on the phone")
        }
        XCTAssertEqual(name, "Ben")

        // A device that forgets everyone takes the voices off the others.
        laptop.voices.forgetAll()
        try settle()
        XCTAssertTrue(phoneVoices.store.voices().isEmpty && studio.voices.voices().isEmpty, "the delete reaches every device")
    }

    // MARK: S1 (#765), Keep recordings deletes only audio and syncs its setting

    func testKeepRecordingsDeletesOnlyTheAudioOnEveryDeviceAndTheSettingSyncs() async throws {
        let old = t0.addingTimeInterval(-40 * 86_400)
        let now = t0
        let studioFolder = try record(on: studio, started: old)
        let phoneStore = LocalMeetingStore(database: phone)
        phoneStore.save(phoneMeeting(id: "rec-1", startedAt: old.addingTimeInterval(3600), processed: true))
        try settle()
        let phoneRef = try XCTUnwrap(phoneStore.meetings().first { $0.id == "rec-1" }?.ref)
        try FileManager.default.createDirectory(at: phoneAudio.url(ref: phoneRef).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("m4a".utf8).write(to: phoneAudio.url(ref: phoneRef))
        _ = try await MeetingAudioSync(storage: phoneAudio).run(peer: StoragePeer(storage: studio.audio), peerNode: studio.node)
        _ = try await MeetingAudioSync(storage: laptop.audio).run(peer: StoragePeer(storage: studio.audio), peerNode: studio.node)

        XCTAssertEqual(KeepRecordings.current(in: laptop.database), .month, "the default until somebody chooses")
        phone.keepRecordings = .week
        try settle()
        XCTAssertEqual(KeepRecordings.current(in: studio.database), .week, "the phone's choice reaches Studio")
        XCTAssertEqual(KeepRecordings.current(in: laptop.database), .week, "and Laptop")

        let removedOnStudio = MeetingAudioCleanup.run(studio.audio, keep: KeepRecordings.current(in: studio.database), now: now)
        let removedOnPhone = MeetingAudioCleanup.run(phoneAudio, keep: phone.keepRecordings, now: now)
        let both = Set([try ref(studioFolder), phoneRef])
        XCTAssertEqual(Set(removedOnStudio), both, "Studio holds the audio of both meetings, its own chunks and the phone's file")
        XCTAssertEqual(Set(removedOnPhone), both, "so does the phone, its own file and the one it fetched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: studioFolder.appendingPathComponent("mic-001.wav").path), "Studio's chunks go")
        XCTAssertTrue(FileManager.default.fileExists(atPath: studioFolder.appendingPathComponent("transcript.md").path), "the transcript stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: studioFolder.appendingPathComponent("summary.md").path), "the summary stays")
        XCTAssertTrue(phoneAudio.wasRemoved(ref: phoneRef))
        let kept = try XCTUnwrap(phoneStore.meetings().first { $0.ref == phoneRef })
        XCTAssertEqual(kept.summary, "Ship on Friday.", "the phone meeting keeps its text")

        // Nothing deleted on one device is deleted on another by sync: Laptop still holds both meetings and its own audio.
        try settle()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: laptop.root.path).count, 2)
        XCTAssertTrue(laptop.audio.expirable().count == 2, "Laptop's audio goes when Laptop's own cleanup runs")
        XCTAssertEqual(MeetingAudioCleanup.run(laptop.audio, keep: .week, now: now).count, 2)
    }

    // MARK: S1 (#766), processing on the chosen device, once, with the phone hand-over

    private func host(on mac: Mac, runs: Runs) -> MeetingProcessingHost {
        MeetingProcessingHost(
            database: mac.database, node: { mac.node }, jobHost: { JobHost.hostNode(mac.database, thisNode: mac.node) },
            hasAudio: { _ in true },
            process: { ref in
                runs.add("\(mac.name):\(ref)")
                return .init(transcript: "# Meeting\n[10:30:05] Me: Ship on Friday.\n", summary: "- Ship on Friday.\n")
            })
    }

    func testAPhoneMeetingIsProcessedOnceOnTheHostWhateverTheDevicesSync() async throws {
        // The phone has no model it needs, so "this phone" hands over to the job host.
        let missing = MeetingProcessingSetting.Models(speechToText: true, diarizer: false, speakerEmbedding: true, summariser: false)
        let setting = MeetingProcessingSetting(chosen: .thisPhone, models: missing, hostName: "Studio")
        XCTAssertEqual(setting.effective, .jobHost, "the meeting goes to Studio")
        XCTAssertEqual(MeetingProcessingSetting.waitingNotice(hostName: "Studio", reachable: false), "Waiting for Studio to make the transcript.")

        let store = LocalMeetingStore(database: phone)
        store.save(phoneMeeting(id: "rec-1"))
        try settle()
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        XCTAssertEqual(MeetingProcessing.need(processedBy: nil, jobHost: studio.node, node: try XCTUnwrap(phone.nodeID)), .waiting(forNode: studio.node))
        XCTAssertTrue(try XCTUnwrap(store.meetings().first).isWaiting)

        let runs = Runs()
        let hostStudio = host(on: studio, runs: runs), hostLaptop = host(on: laptop, runs: runs)
        for _ in 0..<3 {
            _ = await hostLaptop.runPending()
            _ = await hostStudio.runPending()
            try settle()
        }
        XCTAssertEqual(runs.all.count, 1, "one run for the one meeting, whatever the devices synced")
        XCTAssertTrue(try XCTUnwrap(runs.all.first).hasPrefix("studio:"), "the job host ran it")
        let done = try XCTUnwrap(store.meetings().first { $0.ref == ref })
        XCTAssertFalse(done.isWaiting)
        XCTAssertEqual(done.summary, "- Ship on Friday.\n", "the text reached the phone")
        XCTAssertEqual(done.recorder, phone.nodeID, "the phone is still the recording device")
        XCTAssertEqual(laptop.log.meetingRecorders()[ref], phone.nodeID)
    }

    func testAMeetingThePhoneProcessedItselfIsNotProcessedByAnyMac() async throws {
        let store = LocalMeetingStore(database: phone)
        store.save(phoneMeeting(id: "rec-1", processed: true))
        try settle()
        let runs = Runs()
        for _ in 0..<2 {
            _ = await host(on: studio, runs: runs).runPending()
            _ = await host(on: laptop, runs: runs).runPending()
            try settle()
        }
        XCTAssertEqual(runs.all, [], "the marker the phone logged tells both Macs it is done")
        XCTAssertEqual(try XCTUnwrap(store.meetings().first).summary, "Ship on Friday.")
    }

    func testAMeetingRecordedOnLaptopIsProcessedOnlyByStudio() async throws {
        let folder = try record(on: laptop, processed: false)
        let meetingRef = try ref(folder)
        try settle()
        let runs = Runs()
        for _ in 0..<2 {
            _ = await host(on: laptop, runs: runs).runPending()
            _ = await host(on: studio, runs: runs).runPending()
            try settle()
        }
        XCTAssertEqual(runs.all.count, 1)
        XCTAssertEqual(runs.all.first, "studio:\(meetingRef)", "Laptop is not the job host, so it only records")
    }
}
