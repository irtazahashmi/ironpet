import XCTest
import IronPetKit
@testable import IronPetCore

/// What a paired phone keeps of the Mac's inbox items, and how an item the phone reopens reaches the Mac (#1356).
@MainActor
final class InboxPhoneSyncTests: XCTestCase {
    private var directory: URL!
    private var mac: Database!
    private var phone: PhoneCacheDatabase!
    private var peer: MacPeer!
    private var tasks: TaskStore!
    private let t0 = Date(timeIntervalSinceNow: 3_600)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-phone-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        mac = try Database(path: nil, migrations: AppMigrations.all)
        phone = PhoneCacheDatabase(directory: directory.appendingPathComponent("phone", isDirectory: true))
        SyncFiles.shared = SyncFiles(database: mac)
        tasks = TaskStore(database: mac, now: { self.t0 })
        let api = SyncAPI(database: mac)
        api.applied = { [weak self] in self?.tasks.reload() }
        peer = MacPeer(api)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func sync() async throws {
        _ = try await PeerSync.run(local: phone, peer: peer, now: { [t0] in t0 })
    }

    /// A meeting item, and an item the email agent filed with a link and labels.
    private func fileItems() throws -> (meeting: TaskSuggestion, email: TaskSuggestion) {
        let meeting = try XCTUnwrap(tasks.suggest([(title: "Send the notes", due: "2026-12-30", waitingOn: nil)],
                                                  meeting: URL(fileURLWithPath: "/meetings/2026-12-28-planning")).first)
        let reason = try XCTUnwrap(TaskRef.text(["ref": "9", "reason": "Sam asked a question"]))
        let filed = tasks.suggest(TaskSuggestion.Draft(key: "mail-9", title: "Reply to Sam", url: URL(string: "https://mail.example.com/m/9"), labels: ["work"]),
                                  agent: .email, sourceRef: reason)
        return (meeting, try XCTUnwrap(filed.first))
    }

    /// S5
    func testThePhoneGroupsAndShowsTheMacsItemsAsTheMacDoes() async throws {
        let (meeting, email) = try fileItems()
        try await sync()

        let items = try await CachedInboxRemote(database: phone).entries().map { RemoteSuggestion($0) }
        let onPhone = try XCTUnwrap(items.first { $0.id == email.id })
        XCTAssertEqual(onPhone.sources.map(\.kind), email.sources.map(\.kind.rawValue))
        XCTAssertEqual(onPhone.openURL, email.url)
        XCTAssertEqual(onPhone.created.timeIntervalSince1970, email.created.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(onPhone.labels, ["work"])

        let macKinds = Dictionary(uniqueKeysWithValues: tasks.suggestions.map { ($0.id, $0.originKind.rawValue) })
        let phoneGroups = RemoteSuggestion.groups(items, mode: .source)
        for group in phoneGroups {
            for item in group.items { XCTAssertEqual(group.kind, macKinds[item.id], item.title) }
        }
        XCTAssertEqual(Set(phoneGroups.map(\.kind)), [meeting.originKind.rawValue, email.originKind.rawValue])
        XCTAssertEqual(Set(phoneGroups.flatMap(\.items).map(\.id)), [meeting.id, email.id])
    }

    /// S6
    func testAnItemTheMacFiledIsReopenedOnThePhoneAndComesBackToTheMacWithItsOrigin() async throws {
        let (meeting, _) = try fileItems()
        try await sync()
        let remote = CachedInboxRemote(database: phone)
        try await remote.markDone(id: meeting.id)
        let reopened = try await remote.reopen(id: meeting.id)
        XCTAssertEqual(reopened.id, InboxReopen.id(after: meeting.id))
        try await sync()

        let onMac = try XCTUnwrap(tasks.suggestions.first { $0.id == reopened.id })
        XCTAssertEqual(onMac.title, meeting.title)
        XCTAssertEqual(onMac.due, meeting.due)
        XCTAssertEqual(onMac.created.timeIntervalSince1970, meeting.created.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(onMac.origin, meeting.origin, "filed under the meeting, not as the phone's agent")
        XCTAssertEqual(onMac.sources.map(\.kind), meeting.sources.map(\.kind))
        XCTAssertEqual(onMac.sources.map(\.ref), meeting.sources.map(\.ref))
        XCTAssertNil(tasks.suggestions.first { $0.id == meeting.id }, "the old one is deleted on the Mac")
    }

    /// S6, for an item the user filed on the phone.
    func testAnItemTheUserFiledOnThePhoneIsReopenedAndReachesTheMacAsTheUsersOwn() async throws {
        let remote = CachedInboxRemote(database: phone)
        let added = try await remote.addByHand(InboxForm(title: "Buy milk", notes: "Oat", due: "2026-12-30", labels: ["home"]))
        try await sync()
        XCTAssertEqual(tasks.suggestions.map(\.id), [added.id])
        try await remote.markDone(id: added.id)
        let reopened = try await remote.reopen(id: added.id)
        try await sync()

        XCTAssertEqual(tasks.suggestions.map(\.id), [reopened.id], "the old one is deleted and the reopened one is there")
        let onMac = try XCTUnwrap(tasks.suggestions.first)
        XCTAssertEqual([onMac.title, onMac.notes, onMac.due ?? ""], ["Buy milk", "Oat", "2026-12-30"])
        XCTAssertEqual(onMac.labels, ["home"])
        XCTAssertEqual(onMac.origin, .automation(id: "agent:user", name: "You"), "not filed as the phone's agent")
        XCTAssertEqual(onMac.sources.map(\.kind), [.user])
    }
}
