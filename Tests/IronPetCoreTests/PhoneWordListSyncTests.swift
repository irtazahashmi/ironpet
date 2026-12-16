#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// The phone's word list (#979) against a Mac's: a change made on the phone is in its change log and reaches the Mac, a change made on the
/// Mac reaches the phone, and a term the phone writes while its voice store key is missing is logged once the key loads.
@MainActor
final class PhoneWordListSyncTests: XCTestCase {
    private var directory: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("phone-word-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private final class KeyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?
        init(_ value: Data?) { self.value = value }
        var key: Data? { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    private struct Phone {
        let database: StandaloneDatabase
        let voices: StandaloneVoices
        let list: PhoneWordList
        let key: KeyBox
        var log: Database { database.database }
        /// The ids of the terms the change log holds, by name.
        func logged() throws -> Set<String> { Set(try database.changes().filter { $0.recordType == SyncLog.wordTerm }.map(\.recordID)) }
    }

    private struct Mac {
        let database: Database
        let voices: SyncVoices
        let list: WordListStore
    }

    private func phone(keyed: Bool = true) throws -> Phone {
        let folder = directory.appendingPathComponent("phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = StandaloneDatabase(directory: folder)
        let key = KeyBox(keyed ? Data(repeating: 9, count: 32) : nil)
        let voices = StandaloneVoices(database: database, url: folder.appendingPathComponent("voices.enc"), key: { key.key })
        return Phone(database: database, voices: voices, list: PhoneWordList(database: database), key: key)
    }

    private func mac() throws -> Mac {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let key = SymmetricKey(size: .bits256)
        let store = VoiceStore(url: directory.appendingPathComponent("voices-\(UUID().uuidString).enc"), key: { key })
        return Mac(database: database, voices: SyncVoices(database: database, store: store), list: WordListStore(database: database))
    }

    private func exchange(_ phone: Phone, _ mac: Mac, now: Date) throws {
        let fromPhone = try phone.database.changes()
        let fromMac = try mac.database.read { try SyncLog.changes($0) }
        try phone.database.apply(fromMac, now: now)
        try mac.database.write { try SyncLog.apply($0, fromPhone, now: now) }
        mac.list.reload()
    }

    private func spelled(_ terms: [WordTerm]) -> [String] { terms.map { "\($0.term)=\($0.misheard.joined(separator: "|"))" }.sorted() }

    // MARK: S2

    func testAnAddAnEditAndADeleteOnThePhoneAreLoggedAndReachTheMac() async throws {
        let phone = try phone(), mac = try mac()
        XCTAssertTrue(phone.list.add("Langfuse", misheard: ["length fuse"]))
        XCTAssertEqual(try phone.logged(), ["langfuse"], "the add is in the phone's change log")
        try exchange(phone, mac, now: t0)
        XCTAssertEqual(spelled(mac.list.terms), ["Langfuse=length fuse"])

        XCTAssertTrue(phone.list.update(id: "langfuse", term: "LangFuse", misheard: ["length fuse", "lang few"]))
        try exchange(phone, mac, now: t0.addingTimeInterval(60))
        XCTAssertEqual(spelled(mac.list.terms), ["LangFuse=length fuse|lang few"], "the edit keeps the id and reaches the Mac")

        phone.list.remove(id: "langfuse")
        XCTAssertTrue(phone.list.terms.isEmpty)
        try exchange(phone, mac, now: t0.addingTimeInterval(120))
        XCTAssertTrue(mac.list.terms.isEmpty, "the delete reaches the Mac")
        XCTAssertTrue(phone.list.terms.isEmpty)
    }

    func testARenameOnThePhoneRemovesTheOldTermOnTheMac() async throws {
        let phone = try phone(), mac = try mac()
        phone.list.add("Langfuse")
        try exchange(phone, mac, now: t0)
        XCTAssertTrue(phone.list.update(id: "langfuse", term: "Langsmith", misheard: []))
        try exchange(phone, mac, now: t0.addingTimeInterval(60))
        XCTAssertEqual(mac.list.terms.map(\.term), ["Langsmith"])
        XCTAssertEqual(phone.list.terms.map(\.term), ["Langsmith"])
    }

    func testATermFromTheMacShowsOnThePhoneWithItsSource() async throws {
        let phone = try phone(), mac = try mac()
        mac.list.add("IronPet", misheard: ["iron pad"], source: .agent)
        mac.list.add("Langfuse")
        try exchange(phone, mac, now: t0)
        XCTAssertEqual(spelled(phone.list.terms), ["IronPet=iron pad", "Langfuse="])
        XCTAssertEqual(phone.list.terms.first { $0.id == "ironpet" }?.source, .agent)
        // The phone edits what an agent added, and it stays marked as the agent's.
        XCTAssertTrue(phone.list.update(id: "ironpet", term: "IronPet", misheard: ["iron pad", "iron pet"]))
        XCTAssertEqual(phone.list.terms.first { $0.id == "ironpet" }?.source, .agent)
        try exchange(phone, mac, now: t0.addingTimeInterval(60))
        XCTAssertEqual(mac.list.terms.first { $0.id == "ironpet" }?.misheard, ["iron pad", "iron pet"])
    }

    func testARenameOntoAnotherTermIsRefused() async throws {
        let phone = try phone()
        phone.list.add("Langfuse")
        phone.list.add("Langsmith")
        XCTAssertFalse(phone.list.update(id: "langfuse", term: "langsmith", misheard: []))
        XCTAssertFalse(phone.list.update(id: "langfuse", term: "  ", misheard: []))
        XCTAssertFalse(phone.list.add("   "))
        XCTAssertEqual(phone.list.terms.map(\.term).sorted(), ["Langfuse", "Langsmith"])
    }

    func testATermWrittenWithoutTheKeyStaysLocalAndIsLoggedWhenTheKeyLoads() async throws {
        let phone = try phone(keyed: false), mac = try mac()
        phone.list.add("Langfuse")
        XCTAssertEqual(phone.list.terms.map(\.term), ["Langfuse"], "the editor shows the term")
        XCTAssertTrue(try phone.logged().isEmpty, "nothing is logged while the key is missing")
        phone.key.key = Data(repeating: 9, count: 32)
        phone.list.catchUp()
        XCTAssertEqual(try phone.logged(), ["langfuse"])
        try exchange(phone, mac, now: t0)
        XCTAssertEqual(mac.list.terms.map(\.term), ["Langfuse"])
    }
}
