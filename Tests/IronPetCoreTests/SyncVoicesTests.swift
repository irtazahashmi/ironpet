#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// A second device with a voice store of its own, as a second Mac has. The phone keeps no voices, and its sync skips them.
private final class VoiceDevice {
    let database: Database
    let store: VoiceStore
    let sync: SyncVoices

    init(directory: URL, key: SymmetricKey) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try Database(path: directory.appendingPathComponent("device.db"), migrations: AppMigrations.all)
        store = VoiceStore(url: directory.appendingPathComponent("standalone-voices.enc"), key: { key })
        sync = SyncVoices(database: database, store: store)
    }

    var nodeID: String? { NodeIdentity.nodeID(in: database) }
    func changes() throws -> [Change] { try database.read { try SyncLog.changes($0) } }
    func apply(_ batch: [Change], now: Date) throws { try database.write { try SyncLog.apply($0, batch, now: now) } }
}

/// Sync step 7b (#763): named speaker voices sync between two devices. Each device keeps its voices in its own encrypted voice store
/// under its own key, and the change log holds each voiceprint only sealed under that key.
@MainActor
final class SyncVoicesTests: XCTestCase {
    private var directory: URL!
    private var mac: Database!
    private var phone: VoiceDevice!
    private var macStore: VoiceStore!
    private var phoneVoices: VoiceDevice!
    private var macSync: SyncVoices!
    private let macKey = SymmetricKey(size: .bits256)
    private let phoneKey = SymmetricKey(size: .bits256)
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-voices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try makeDevices()
    }

    override func tearDown() async throws {
        macSync = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeDevices(macModel: String = VoiceStore.currentModelId) throws {
        mac = try Database(path: nil, migrations: AppMigrations.all)
        macStore = VoiceStore(url: directory.appendingPathComponent("mac-voices.enc"), key: { [macKey] in macKey }, modelId: macModel)
        macSync = SyncVoices(database: mac, store: macStore)
        phone = try VoiceDevice(directory: directory.appendingPathComponent("phone", isDirectory: true), key: phoneKey)
        phoneVoices = phone
    }

    /// A 256 float embedding that points mostly along `axis`.
    private func embedding(_ axis: Int, tilt: Float = 0) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[axis] = 1
        vector[(axis + 1) % 256] = tilt
        return vector
    }

    /// The pages one device sends the other, read the way the wire reads them, applied on the other.
    private func sync(now: Date? = nil) throws {
        let now = now ?? t0
        let fromMac = try mac.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }
        let fromPhone = try phone.database.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }
        try phone.apply(fromMac, now: now)
        try mac.write { try SyncLog.apply($0, fromPhone, now: now) }
    }

    private func names(_ store: VoiceStore) -> [String] { store.voices().map(\.name).sorted() }

    // MARK: S1

    func testAVoiceNamedOnTheMacLabelsThatPersonInAMeetingTheMacsPhoneTranscribes() async throws {
        let ana = try XCTUnwrap(macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))
        XCTAssertTrue(phoneVoices.store.voices().isEmpty)

        try sync()

        let synced = try XCTUnwrap(phoneVoices.store.voices().first)
        XCTAssertEqual(synced.id, ana.id)
        XCTAssertEqual(synced.name, "Ana")
        XCTAssertEqual(synced.centroid, ana.centroid, "the voiceprint arrives bit for bit")
        XCTAssertEqual(synced.seconds, 20, accuracy: 0.001)
        XCTAssertEqual(synced.confirmedMeetings, 1)

        // The phone transcribes a meeting where somebody close to Ana's centroid speaks.
        var table = MeetingSpeakerTable()
        let speaker = ChunkSpeaker(localId: "x", embedding: embedding(3, tilt: 0.05), turns: [0...10])
        let assigned = table.link(ChunkDiarization(speakers: [speaker]), chunkURL: directory, store: phoneVoices.store.candidates)
        let id = try XCTUnwrap(assigned["x"])
        XCTAssertEqual(table.speaker(id)?.displayName, "Ana")
    }

    func testAVoiceNamedOnThePhoneLabelsThatPersonOnTheMac() async throws {
        phoneVoices.store.enroll(name: "Ben", embedding: embedding(7), seconds: 12, now: t0)
        try sync()
        XCTAssertEqual(names(macStore), ["Ben"])
        guard case .known(_, let name, _) = SpeakerMatcher.match(embedding(7, tilt: 0.02), against: macStore.candidates) else {
            return XCTFail("the Mac should recognise Ben")
        }
        XCTAssertEqual(name, "Ben")
    }

    func testSyncingAgainChangesNothingAndAppliedVoicesAreNotLoggedAsLocalChanges() async throws {
        macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0)
        try sync()
        let phoneNode = try XCTUnwrap(phone.nodeID)
        let before = try phone.changes()
        XCTAssertTrue(before.filter { $0.nodeID == phoneNode && $0.recordType == SyncLog.voice }.isEmpty, "the phone logged nothing it applied")
        try sync()
        try sync()
        XCTAssertEqual(try phone.changes().count, before.count)
    }

    // MARK: S2

    func testARenameAndADeleteOnOneDeviceShowOnTheOther() async throws {
        let ana = try XCTUnwrap(macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))
        try sync()

        try macStore.rename(id: ana.id, to: "Anna")
        try sync(now: t0.addingTimeInterval(60))
        XCTAssertEqual(names(phoneVoices.store), ["Anna"])
        XCTAssertEqual(phoneVoices.store.voices().first?.centroid, ana.centroid, "a rename keeps the voiceprint")

        try phoneVoices.store.rename(id: ana.id, to: "Ana Maria")
        try sync(now: t0.addingTimeInterval(120))
        XCTAssertEqual(names(macStore), ["Ana Maria"])

        phoneVoices.store.forget(id: ana.id)
        try sync(now: t0.addingTimeInterval(180))
        XCTAssertTrue(macStore.voices().isEmpty)
        XCTAssertTrue(phoneVoices.store.voices().isEmpty)
    }

    func testADeleteWinsOverARenameMadeBeforeIt() async throws {
        let ana = try XCTUnwrap(macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))
        try sync()

        // The Mac renames, then the phone deletes, before either has seen the other's change.
        try macStore.rename(id: ana.id, to: "Anna")
        phoneVoices.store.forget(id: ana.id)
        try sync(now: t0.addingTimeInterval(60))

        XCTAssertTrue(macStore.voices().isEmpty)
        XCTAssertTrue(phoneVoices.store.voices().isEmpty)
        try sync(now: t0.addingTimeInterval(120))
        XCTAssertTrue(macStore.voices().isEmpty, "the voice does not come back")
    }

    func testForgettingAllVoicesDeletesThemOnTheOtherDevice() async throws {
        macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0)
        macStore.enroll(name: "Ben", embedding: embedding(9), seconds: 20, now: t0)
        try sync()
        XCTAssertEqual(names(phoneVoices.store), ["Ana", "Ben"])
        macStore.forgetAll()
        try sync(now: t0.addingTimeInterval(60))
        XCTAssertTrue(phoneVoices.store.voices().isEmpty)
    }

    func testForgettingAVoiceBlanksItsVoiceprintInTheLogOnBothDevices() async throws {
        let ana = try XCTUnwrap(macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))
        try sync()
        macStore.forget(id: ana.id)
        try sync(now: t0.addingTimeInterval(60))
        XCTAssertTrue(phoneVoices.store.voices().isEmpty)
        for database in [mac!, phone.database] {
            let rows = try database.read { db in
                try db.rows("SELECT value FROM sync_changes WHERE record_type = 'voice' AND field = 'centroid' UNION ALL SELECT value FROM sync_versions WHERE record_type = 'voice' AND field = 'centroid'")
            }
            XCTAssertFalse(rows.isEmpty)
            for row in rows { XCTAssertEqual(row[0] as? String, "null") }
        }
    }

    // MARK: S3

    func testAVoiceOfAnotherEmbeddingModelIsNotUsedByTheReceiver() async throws {
        try makeDevices(macModel: "another-model-v2")
        macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0)
        try sync()
        XCTAssertTrue(phoneVoices.store.voices().isEmpty)
        XCTAssertTrue(phoneVoices.store.candidates.isEmpty)
        XCTAssertFalse(phoneVoices.store.hasFile, "nothing is stored for it")
    }

    // MARK: S4

    func testNoVoiceprintIsInTheChangeLogOrAnyFileExceptTheEncryptedVoiceStores() async throws {
        let ana = try XCTUnwrap(macStore.enroll(name: "Ana", embedding: embedding(3, tilt: 0.3), seconds: 20, now: t0))
        try sync()
        let plain = VoicePlain(ana.centroid)

        // The Mac's change log rows and the phone's.
        for database in [mac!, phone.database] {
            let rows = try database.read { db in
                try db.rows("SELECT value FROM sync_changes WHERE record_type = 'voice'").compactMap { $0[0] as? String }
                    + db.rows("SELECT value FROM sync_versions WHERE record_type = 'voice'").compactMap { $0[0] as? String }
            }
            XCTAssertFalse(rows.isEmpty)
            for row in rows { XCTAssertFalse(plain.isIn(Data(row.utf8)), "a log row holds the voiceprint in the clear: \(row.prefix(60))") }
        }
        let centroids = try mac.read { try $0.rows("SELECT value FROM sync_changes WHERE record_type = 'voice' AND field = 'centroid'") }
        XCTAssertEqual(centroids.count, 1)
        XCTAssertTrue((centroids[0][0] as? String ?? "").contains("sealed1:"))

        // The same voiceprint is sealed differently on each device: each uses its own key.
        let phoneSealed = try phone.database.read { try $0.rows("SELECT value FROM sync_versions WHERE record_type = 'voice' AND field = 'centroid'") }
        XCTAssertNotEqual(phoneSealed.first?.first as? String, centroids[0][0] as? String)

        // Every file of the phone's folder, the database and its write-ahead log included.
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        XCTAssertGreaterThan(files.count, 3)
        for file in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            let data = try Data(contentsOf: file)
            XCTAssertFalse(plain.isIn(data), "\(file.lastPathComponent) holds the voiceprint in the clear")
        }

        // The voice store of each device opens with its own key and with no other.
        XCTAssertEqual(phoneVoices.store.voices().first?.centroid, ana.centroid)
        let wrong = VoiceStore(url: directory.appendingPathComponent("phone/standalone-voices.enc"), key: { [macKey] in macKey })
        XCTAssertTrue(wrong.voices().isEmpty)
    }

    func testTheWireCarriesTheVoiceprintSoTheReceiverCanSealItAgain() async throws {
        let ana = try XCTUnwrap(macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))
        let changes = try mac.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }
        let centroid = try XCTUnwrap(changes.first { $0.field == SyncLog.voiceCentroid })
        let text = try XCTUnwrap(SyncLog.value(centroid.value) as? String)
        XCTAssertEqual(Data(base64Encoded: text)?.count, ana.centroid.count * 4)
        // The same check the log test makes finds the voiceprint here, so that test would notice a plain one.
        XCTAssertTrue(VoicePlain(ana.centroid).isIn(Data(centroid.value.utf8)))
    }

    func testAPageIsRefusedWhenTheKeyThatSealsAVoiceprintIsMissing() async throws {
        let available = LockedFlag(true)
        let store = VoiceStore(url: directory.appendingPathComponent("flaky.enc"), key: { [macKey] in available.value ? macKey : nil })
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let sync = SyncVoices(database: database, store: store)
        store.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0)
        available.value = false
        XCTAssertThrowsError(try database.read { try SyncExchange.page($0, since: [:], limit: 1000) }) { error in
            XCTAssertEqual(error as? SyncSeal.Unavailable, SyncSeal.Unavailable())
        }
        available.value = true
        XCTAssertFalse(try database.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }.isEmpty)
        withExtendedLifetime(sync) {}
    }

    // MARK: Same person on two devices

    func testTheSamePersonEnrolledOnBothDevicesBecomesOneVoiceOnBoth() async throws {
        let onMac = try XCTUnwrap(macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))
        let onPhone = try XCTUnwrap(phoneVoices.store.enroll(name: "ana", embedding: embedding(3, tilt: 0.2), seconds: 10, now: t0))
        XCTAssertNotEqual(onMac.id, onPhone.id)

        try sync()
        try sync(now: t0.addingTimeInterval(60))
        try sync(now: t0.addingTimeInterval(120))

        let kept = min(onMac.id, onPhone.id)
        for store in [macStore!, phoneVoices.store] {
            XCTAssertEqual(store.voices().count, 1)
            let voice = try XCTUnwrap(store.voices().first)
            XCTAssertEqual(voice.id, kept)
            XCTAssertEqual(voice.seconds, 30, accuracy: 0.01, "the speech of both is counted")
            XCTAssertEqual(voice.confirmedMeetings, 2)
            XCTAssertEqual(voice.created, min(onMac.created, onPhone.created))
        }
        XCTAssertEqual(macStore.voices().first?.centroid, phoneVoices.store.voices().first?.centroid)
        // Weighted by seconds: the 20 s voiceprint pulls the centroid harder than the 10 s one.
        let merged = try XCTUnwrap(macStore.voices().first).centroid
        XCTAssertGreaterThan(SpeakerMatcher.cosine(merged, onMac.centroid), SpeakerMatcher.cosine(merged, onPhone.centroid))

        let again = try mac.read { try SyncLog.changes($0) }.count + (try phone.changes().count)
        try sync(now: t0.addingTimeInterval(180))
        XCTAssertEqual(try mac.read { try SyncLog.changes($0) }.count + (try phone.changes().count), again, "the devices settled")
    }

    func testAnEnrollmentOnOneDeviceAfterASyncReachesTheOtherAndKeepsTheCentroid() async throws {
        macStore.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0)
        try sync()
        let more = try XCTUnwrap(phoneVoices.store.enroll(name: "Ana", embedding: embedding(3, tilt: 0.1), seconds: 10, now: t0.addingTimeInterval(30)))
        try sync(now: t0.addingTimeInterval(60))
        let onMac = try XCTUnwrap(macStore.voices().first)
        XCTAssertEqual(onMac.centroid, more.centroid)
        XCTAssertEqual(onMac.seconds, 30, accuracy: 0.01)
        XCTAssertEqual(macStore.voices().count, 1)
    }

    // MARK: Catching up

    func testVoicesStoredBeforeTheLogWasAttachedAreLoggedAtLaunch() async throws {
        let store = VoiceStore(url: directory.appendingPathComponent("early.enc"), key: { [macKey] in macKey })
        let early = try XCTUnwrap(store.enroll(name: "Cleo", embedding: embedding(5), seconds: 20, now: t0))
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let sync = SyncVoices(database: database, store: store)
        let changes = try database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.voice }
        XCTAssertEqual(Set(changes.map(\.recordID)), [early.id])
        withExtendedLifetime(sync) {}
    }

    func testAMacWithNoVoicesNeverAsksForTheKey() async throws {
        let asked = LockedFlag(false)
        let store = VoiceStore(url: directory.appendingPathComponent("none.enc"), key: { asked.value = true; return nil })
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let sync = SyncVoices(database: database, store: store)
        XCTAssertFalse(asked.value)
        withExtendedLifetime(sync) {}
    }

    func testDatabaseBackedVoiceStoreCatchUpAndSyncApplyDoNotDeadlockDatabaseQueue() async throws {
        let db = try Database(path: nil, migrations: AppMigrations.all)
        let store = VoiceStore(database: db, key: { [macKey] in macKey })
        let local = try XCTUnwrap(store.enroll(name: "Ana", embedding: embedding(3), seconds: 20, now: t0))

        // Catching up on startup reads voices and applies synced changes while already inside db.write.
        let sync = SyncVoices(database: db, store: store)
        let logged = try db.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.voice }
        XCTAssertEqual(Set(logged.map(\.recordID)), [local.id])

        // Applying an incoming voice from another device also runs inside db.write.
        phoneVoices.store.enroll(name: "Ben", embedding: embedding(7), seconds: 12, now: t0)
        let fromPhone = try phone.database.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }
        try db.write { try SyncLog.apply($0, fromPhone, now: t0) }

        XCTAssertEqual(names(store), ["Ana", "Ben"])
        withExtendedLifetime(sync) {}
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ value: Bool) { flag = value }
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// The ways a voiceprint can appear in a file: its raw bytes, the base64 of them, and its floats written out.
private struct VoicePlain {
    let base64: Data
    let raw: Data
    let text: Data

    init(_ centroid: [Float]) {
        func bytes(_ floats: [Float]) -> Data {
            var data = Data()
            for value in floats { var bits = value.bitPattern.littleEndian; withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) } }
            return data
        }
        let nonzero = Array(centroid.filter { $0 != 0 }.prefix(2))
        raw = bytes(nonzero)
        base64 = Data(bytes(centroid).base64EncodedString().prefix(80).utf8)
        text = Data(nonzero.map { "\($0)" }.joined(separator: ",").utf8)
    }

    func isIn(_ data: Data) -> Bool {
        data.range(of: base64) != nil || data.range(of: raw) != nil || data.range(of: text) != nil
    }
}
