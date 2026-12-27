import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// Polls until `condition` holds, for work that finishes on the main actor after a background read.
@MainActor
func notificationsUntil(_ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
}

/// A store whose first background load has finished, so counts and events start from a known state.
@MainActor
func loaded(_ store: NotificationStore) async -> NotificationStore {
    await notificationsUntil { store.isLoaded }
    return store
}

/// The notification store: every bubble kept with its full text and links.
@MainActor
final class NotificationStoreTests: XCTestCase {
    private var dir: URL!
    private var clock = Date(timeIntervalSince1970: 1_774_008_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("notifications-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func memoryStore() async throws -> NotificationStore {
        await loaded(NotificationStore(database: try Database(path: nil, migrations: AppMigrations.all), now: { [unowned self] in clock }))
    }

    private func draft(_ title: String, source: String = "mail", type: NotificationType = .reminder, description: String = "",
                       links: [NotificationLink] = []) -> NotificationDraft {
        NotificationDraft(source: source, type: type, title: title, description: description, links: links)
    }

    // S3
    func testReadStateAndTheUnreadCount() async throws {
        let store = try await memoryStore()
        let a = try XCTUnwrap(store.add(draft("A")))
        _ = store.add(draft("B"))
        XCTAssertEqual(store.unreadCount, 2)
        store.markRead(a.id)
        XCTAssertEqual(store.unreadCount, 1)
        let readItem = await store.get(a.id)
        XCTAssertEqual(readItem?.read, clock)
        store.markRead(a.id)
        XCTAssertEqual(store.unreadCount, 1, "reading twice changes nothing")
        store.markAllRead()
        XCTAssertEqual(store.unreadCount, 0)
        let unreadLeft = await store.list(.init(unreadOnly: true))
        XCTAssertEqual(unreadLeft.count, 0)
    }

    // S4
    // S7
    func testRowsAndReadStateSurviveReopeningTheDatabase() async throws {
        let file = dir.appendingPathComponent("ironpet.db")
        var store: NotificationStore? = NotificationStore(database: try Database(path: file, migrations: AppMigrations.all), now: { [unowned self] in clock })
        let link = NotificationLink(.thread, "t1", label: "Run")
        let first = try XCTUnwrap(store?.add(draft("Report", type: .backgroundResult, description: "Line one\n\nLine two", links: [link])))
        _ = store?.add(draft("Other"))
        store?.markRead(first.id)
        store = nil
        await BackgroundIO.waitForAll()

        let reopened = await loaded(NotificationStore(database: try Database(path: file, migrations: AppMigrations.all), now: { [unowned self] in clock }))
        XCTAssertEqual(reopened.unreadCount, 1)
        let reopenedItem = await reopened.get(first.id)
        let item = try XCTUnwrap(reopenedItem)
        XCTAssertEqual(item.description, "Line one\n\nLine two")
        XCTAssertEqual(item.links, [link])
        XCTAssertEqual(item.read, clock)
        XCTAssertEqual(item.type, .backgroundResult)
    }

    func testMigrationAddsTheTablesToAFileFromTheVersionBefore() throws {
        let file = dir.appendingPathComponent("ironpet.db")
        let before = AppMigrations.all.filter { $0.version < 530 }
        XCTAssertEqual(try Database(path: file, migrations: before).schemaVersion, before.map(\.version).max())
        let store = NotificationStore(database: try Database(path: file, migrations: AppMigrations.all))
        XCTAssertNotNil(store.add(draft("New")))
        XCTAssertEqual(NotificationStore.migrations.map(\.version), [530, 555])
    }

    func testListIsNewestFirstAndFilters() async throws {
        let store = try await memoryStore()
        _ = store.add(draft("Old", source: "mail"))
        clock = clock.addingTimeInterval(60)
        _ = store.add(draft("Mid", source: "ci", type: .scriptBubble))
        clock = clock.addingTimeInterval(60)
        _ = store.add(draft("New", source: "mail", type: .backgroundResult))
        let titles0 = await store.list().map(\.title)
        XCTAssertEqual(titles0, ["New", "Mid", "Old"])
        let titles1 = await store.list(.init(source: "mail")).map(\.title)
        XCTAssertEqual(titles1, ["New", "Old"])
        let titles2 = await store.list(.init(type: .scriptBubble)).map(\.title)
        XCTAssertEqual(titles2, ["Mid"])
        let titles3 = await store.list(.init(since: clock.addingTimeInterval(-60))).map(\.title)
        XCTAssertEqual(titles3, ["New", "Mid"])
        let titles4 = await store.list(.init(until: clock.addingTimeInterval(-60))).map(\.title)
        XCTAssertEqual(titles4, ["Old"])
        let titles5 = await store.list(.init(limit: 1)).map(\.title)
        XCTAssertEqual(titles5, ["New"])
        let sources = await store.sources()
        XCTAssertEqual(sources, ["ci", "mail"])
    }

    func testSummaryDefaultsToTheFirstLineOrFirst140Characters() async throws {
        let store = try await memoryStore()
        let heading = try XCTUnwrap(store.add(draft("T", description: "## Findings\nSecond line")))
        XCTAssertEqual(heading.summary, "Findings")
        let long = try XCTUnwrap(store.add(draft("T", description: String(repeating: "word ", count: 60))))
        XCTAssertEqual(long.summary.count, 140)
        XCTAssertTrue(long.summary.hasSuffix("…"))
        XCTAssertEqual(NotificationDraft.summary(of: "Drafted **v2.4** with `swift test`"), "Drafted v2.4 with swift test")
        let bare = try XCTUnwrap(store.add(draft("Only a title")))
        XCTAssertEqual(bare.summary, "Only a title")
    }

    func testDescriptionIsCappedAtSixtyFourKiBWithoutSplittingACharacter() async throws {
        let store = try await memoryStore()
        let big = String(repeating: "é", count: 40_000)
        let item = try XCTUnwrap(store.add(draft("Big", description: big)))
        XCTAssertLessThanOrEqual(item.description.utf8.count, NotificationDraft.maxDescription + "\n(cut off)".utf8.count)
        XCTAssertTrue(item.description.hasSuffix("(cut off)"))
        let stored = await store.list()
        XCTAssertEqual(stored.first?.description, item.description)
    }

    func testRowsOlderThanNinetyDaysArePrunedAndNothingElseIs() async throws {
        let store = try await memoryStore()
        let old = try XCTUnwrap(store.add(draft("Old", links: [NotificationLink(.task, "t")])))
        clock = clock.addingTimeInterval(89 * 86_400)
        let recent = try XCTUnwrap(store.add(draft("Recent")))
        store.markRead(old.id)
        clock = clock.addingTimeInterval(2 * 86_400)
        store.prune()
        await notificationsUntil { !store.page.contains { $0.id == old.id } }
        let rows = await store.list()
        XCTAssertEqual(rows.map(\.id), [recent.id])
        XCTAssertEqual(store.unreadCount, 1)
    }

    // S5
    func testLinksKeepOnlyValidKindsAndHttpURLs() {
        let parsed = NotificationLink.parse([
            ["kind": "url", "ref": "https://example.com/pr/1", "label": "PR"],
            ["kind": "task", "ref": "t-1"],
            ["kind": "url", "ref": "ftp://example.com/x"],
            ["kind": "url", "ref": "javascript:alert(1)"],
            ["kind": "email", "ref": "a@b.c"],
            ["kind": "file", "ref": ""],
            "not an object",
        ])
        XCTAssertEqual(parsed.links.map(\.kind), [.url, .task])
        XCTAssertEqual(parsed.links.first?.label, "PR")
        XCTAssertEqual(parsed.dropped, 5)
        let many = NotificationLink.parse((0..<15).map { ["kind": "task", "ref": "t\($0)"] })
        XCTAssertEqual(many.links.count, NotificationLink.maxLinks)
        XCTAssertEqual(many.dropped, 5)
    }

    func testEachLinkKindOpensItsTarget() {
        var opened: [String] = []
        let opener = NotificationLinkOpener(openURL: { opened.append("url \($0.absoluteString)") },
                                            openFile: { opened.append("file \($0.path)") },
                                            openThread: { opened.append("thread \($0)") }, openSession: { opened.append("session \($0)") },
                                            openTask: { opened.append("task \($0)") }, openAlert: { opened.append("alert \($0)") })
        for link in [NotificationLink(.url, "https://example.com"), NotificationLink(.file, "/tmp/report.md"), NotificationLink(.thread, "t1"),
                     NotificationLink(.session, "s1"), NotificationLink(.task, "task-9"), NotificationLink(.alert, "automation:a:b"),
                     NotificationLink(.url, "file:///etc/passwd")] {
            opener.open(link)
        }
        XCTAssertEqual(opened, ["url https://example.com", "file /tmp/report.md", "thread t1", "session s1", "task task-9", "alert automation:a:b"])
    }

    // S2
    func testABubbleClickSelectsTheEntryAndMarksItRead() async throws {
        let store = try await memoryStore()
        let item = try XCTUnwrap(store.add(draft("Report", description: "Full text")))
        let model = NotificationsModel(api: NotificationsAPI(store: store))
        await notificationsUntil { model.isLoaded }
        XCTAssertEqual(model.unread, 1)
        let window = IronPetWindowModel(defaults: makeTestDefaults("notif").defaults)
        window.openNotification(item.id)
        XCTAssertEqual(window.section, .notifications)
        XCTAssertEqual(window.focusNotification, item.id)
        model.select(item.id)
        XCTAssertEqual(model.expanded, item.id)
        await notificationsUntil { model.unread == 0 }
        XCTAssertEqual(model.unread, 0)
        XCTAssertEqual(model.items.first?.description, "Full text")
        model.toggle(item.id)
        XCTAssertNil(model.expanded)
    }

    func testTheSectionSitsNextToAlertsAndHidesBubbles() {
        let all = IronPetSection.shown(chat: true, transcripts: true, automations: true)
        let alerts = all.firstIndex(of: .alerts)!
        XCTAssertEqual(all[alerts + 1], .notifications)
        XCTAssertTrue(IronPetSection.notifications.hidesBubbles)
        XCTAssertFalse(IronPetSection.shown(chat: true, transcripts: true, automations: true, notifications: false).contains(.notifications))
    }
}

/// What the automation service stores when it shows a bubble.
@MainActor
final class NotificationServiceTests: AutomationTestCase {
    private var threads: URL!
    private var savedThreads: URL!
    private var store: NotificationStore!

    override func setUp() async throws {
        try await super.setUp()
        savedThreads = ThreadStore.directory
        ThreadStore.directory = dir.appendingPathComponent("threads")
        store = NotificationStore(database: try Database(path: nil, migrations: AppMigrations.all))
    }

    override func tearDown() async throws {
        ThreadStore.directory = savedThreads
        try await super.tearDown()
    }

    private func job(quiet: String? = nil) -> Automation {
        Automation(id: "mail", name: "Check mail", trigger: .init(type: "interval", minutes: 60, clock: "wall"),
                   action: .init(type: "prompt", prompt: "Check my mail", agent: "cursor", quiet: quiet.map { .init(stringLiteral: $0) }, session: "own"))
    }

    private let report = "Checked 3 mails.\n\nTwo need a reply:\n- Invoice from a vendor\n- Question about Friday\n\nThe third is a newsletter."

    // S1
    func testALongBackgroundReplyBecomesTheDescriptionAndTheBubbleShowsOneLine() async {
        let rig = makeRig([job()])
        rig.service.notifications = store
        rig.service.latestThread = { _ in "thread-7" }
        rig.service.runSession = { [report] _, _, _ in .success(report) }
        run(rig, minutes: 60)
        await until("the notification") { self.store.page.count == 1 }

        let item = store.page[0]
        XCTAssertEqual(item.title, "Check mail")
        XCTAssertEqual(item.source, "mail")
        XCTAssertEqual(item.type, .backgroundResult)
        XCTAssertEqual(item.summary, "Checked 3 mails.")
        XCTAssertEqual(item.description, report)
        XCTAssertEqual(item.links, [NotificationLink(.thread, "thread-7", label: "Run in chat history")])
        let notice = rig.notices.last("automation:mail")
        XCTAssertEqual(notice?.title, "Check mail")
        XCTAssertEqual(notice?.body, "Checked 3 mails.")
        XCTAssertEqual(notice?.notificationID, item.id)
    }

    // S7
    func testAQuietRunStoresNothing() async {
        let rig = makeRig([job(quiet: "NOTHING_NEW")])
        rig.service.notifications = store
        rig.service.runSession = { _, _, _ in .success("NOTHING_NEW") }
        run(rig, minutes: 60)
        await until("the quiet run") { rig.service.history("mail", limit: 5).first?["output"] as? String == "no changes" }
        XCTAssertTrue(store.page.isEmpty)
        XCTAssertNil(rig.notices.last("automation:mail"))
    }

    // S3
    func testDoneMarksTheNotificationReadAndSnoozeLeavesItUnread() {
        let rig = makeRig([bubble("water", minutes: 5)])
        rig.service.notifications = store
        run(rig, minutes: 5)
        let notice = rig.notices.last("automation:water")
        XCTAssertEqual(store.unreadCount, 1)
        XCTAssertEqual(store.page.first?.type, .reminder)
        let snooze = notice?.buttons.first { $0.title.hasPrefix("Snooze") }
        snooze?.run()
        XCTAssertEqual(store.unreadCount, 1)
        notice?.buttons.first { $0.title == "Done" }?.run()
        XCTAssertEqual(store.unreadCount, 0)
    }

    // S5
    func testAScriptBubbleStoresItsDescriptionAndValidLinks() {
        let a = bubble("script", minutes: 60)
        let rig = makeRig([a])
        rig.service.notifications = store
        rig.service.perform([["type": "bubble", "title": "Release ready", "body": "v2 is out", "description": "## Notes\nAll green.",
                              "links": [["kind": "url", "ref": "https://example.com/release", "label": "Release"],
                                        ["kind": "task", "ref": "ship-v2"],
                                        ["kind": "carrier-pigeon", "ref": "x"],
                                        ["kind": "url", "ref": "ftp://example.com/x"]]]], for: a, firstRun: false)
        let item = store.page.first
        XCTAssertEqual(item?.type, .scriptBubble)
        XCTAssertEqual(item?.title, "Release ready")
        XCTAssertEqual(item?.description, "## Notes\nAll green.")
        XCTAssertEqual(item?.links.map(\.kind), [.url, .task])
        XCTAssertTrue((rig.service.history("script", limit: 5).first?["output"] as? String ?? "").contains("2 link(s) left out"))
    }

    func testAnAlertCarriesItsDescriptionAndLinksToTheSignal() {
        let a = bubble("ci", minutes: 60)
        let rig = makeRig([a])
        var signals: [Signal] = []
        rig.service.alert = { signal, _ in signals.append(signal) }
        rig.service.perform([["type": "alert", "id": "pr1", "title": "CI failed", "description": "3 tests failed",
                              "links": [["kind": "session", "ref": "s9"]]]], for: a, firstRun: false)
        XCTAssertEqual(signals.first?.detail, "3 tests failed")
        XCTAssertEqual(signals.first?.links, [NotificationLink(.session, "s9")])
        let draft = NotificationDraft(signal: signals[0])
        XCTAssertEqual(draft.type, .alertAnnouncement)
        XCTAssertEqual(draft.source, "ci")
        XCTAssertEqual(draft.links.map(\.kind), [.session, .alert])
        XCTAssertEqual(draft.description, "3 tests failed")
    }

    func testAnApprovalRequestIsStoredAsAnApproval() {
        let danger = Automation(id: "danger", name: "Danger", trigger: .init(type: "interval", minutes: 5, clock: "wall"),
                                action: .init(type: "shell", command: "echo hi"), createdBy: "agent:mcp")
        let rig = makeRig([danger])
        rig.service.notifications = store
        // The first ask came while the rig started; a run asks again.
        run(rig, minutes: 5)
        let item = store.page.first
        XCTAssertEqual(item?.type, .approval)
        XCTAssertEqual(item?.source, "danger")
        XCTAssertTrue(item?.description.contains("echo hi") == true)
    }
}

/// The bubbles that do not come from an automation. `Announcer` needs a `Notifier`, which cannot start outside an app bundle, so
/// the drafts it stores are tested directly.
@MainActor
final class NotificationDraftTests: XCTestCase {
    func testAnAlertAnnouncementKeepsItsURLAndLinksToTheAlert() {
        let signal = Signal(id: "automation:github:pr-84", title: "Fix login", subtitle: "demo/app #84", url: URL(string: "https://example.com/pull/84"),
                            label: "CI failed", symbol: "xmark.octagon.fill", mood: .failed, ask: nil)
        let draft = NotificationDraft(signal: signal)
        XCTAssertEqual(draft.type, .alertAnnouncement)
        XCTAssertEqual(draft.source, "github")
        XCTAssertEqual(draft.title, "CI failed: Fix login")
        XCTAssertEqual(draft.links.map(\.kind), [.url, .alert])
        XCTAssertEqual(NotificationDraft(signal: Signal(id: "other", title: "t", subtitle: "", url: nil, label: "l", symbol: "bell", mood: .done)).source, "system")
    }

    func testANoticeBecomesADraftWithItsURLAsALink() {
        var notice = AutomationNotice(id: "n", symbol: "bell", title: "Title", body: "First line\nSecond line", automationIDs: ["mail"],
                                      url: URL(string: "https://example.com/x"))
        notice.notificationType = .scriptBubble
        let draft = NotificationDraft(notice: notice)
        XCTAssertEqual(draft.source, "mail")
        XCTAssertEqual(draft.summary, "First line")
        XCTAssertEqual(draft.description, "First line\nSecond line")
        XCTAssertEqual(draft.links, [NotificationLink(.url, "https://example.com/x")])
        XCTAssertEqual(NotificationDraft(notice: AutomationNotice(id: "m", symbol: "bell", title: "T")).source, "system")
    }
}

/// The agent-facing tools and the CLI.
@MainActor
final class NotificationMCPTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_774_008_000)
    private var store: NotificationStore!
    private var api: NotificationsAPI!

    override func setUp() async throws {
        store = NotificationStore(database: try Database(path: nil, migrations: AppMigrations.all), now: { [unowned self] in clock })
        api = NotificationsAPI(store: store)
        await notificationsUntil { store.isLoaded }
    }

    private func result(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        switch await NotificationMCP.call(name, args, api: api, now: clock) {
        case .success(let value): return try XCTUnwrap(value as? [String: Any])
        case .failure(let error): throw error
        }
    }

    // S6
    func testListReturnsTodaysNotificationsNewestFirstAndGetReturnsTheFullText() async throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: clock)
        clock = today.addingTimeInterval(-3600)
        _ = store.add(NotificationDraft(source: "mail", type: .reminder, title: "Yesterday"))
        clock = today.addingTimeInterval(3600)
        _ = store.add(NotificationDraft(source: "mail", type: .reminder, title: "First today"))
        clock = today.addingTimeInterval(7200)
        let report = try XCTUnwrap(store.add(NotificationDraft(source: "ci", type: .backgroundResult, title: "Report", description: "Long text\nmore",
                                                               links: [NotificationLink(.url, "https://example.com/r", label: "Run")])))
        let list = try await result("notifications_list", ["since": "today"])
        let rows = try XCTUnwrap(list["notifications"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["title"] as? String }, ["Report", "First today"])
        XCTAssertEqual(rows[0]["source"] as? String, "ci")
        XCTAssertEqual(rows[0]["type"] as? String, "background_result")
        XCTAssertEqual(rows[0]["read"] as? Bool, false)
        XCTAssertEqual(rows[0]["summary"] as? String, "Long text")
        XCTAssertNil(rows[0]["description"], "the list leaves the full text to notifications_get")

        let full = try await result("notifications_get", ["id": report.id])
        XCTAssertEqual(full["description"] as? String, "Long text\nmore")
        XCTAssertEqual((full["links"] as? [[String: Any]])?.first?["ref"] as? String, "https://example.com/r")
        XCTAssertEqual((full["links"] as? [[String: Any]])?.first?["kind"] as? String, "url")
    }

    func testListFiltersAndNeverMarksAnythingRead() async throws {
        _ = store.add(NotificationDraft(source: "mail", type: .reminder, title: "A"))
        let b = try XCTUnwrap(store.add(NotificationDraft(source: "ci", type: .digest, title: "B")))
        store.markRead(b.id)
        let bySource = try await result("notifications_list", ["source": "ci"])
        XCTAssertEqual((bySource["notifications"] as? [Any])?.count, 1)
        let byType = try await result("notifications_list", ["type": "reminder"])
        XCTAssertEqual((byType["notifications"] as? [Any])?.count, 1)
        let unreadOnly = try await result("notifications_list", ["unread_only": true])
        XCTAssertEqual((unreadOnly["notifications"] as? [[String: Any]])?.first?["title"] as? String, "A")
        _ = try await result("notifications_get", ["id": b.id])
        XCTAssertEqual(store.unreadCount, 1)
    }

    func testBadArgumentsAnswerWithAMessage() async {
        for (name, args) in [("notifications_list", ["type": "nope"]), ("notifications_list", ["since": "last tuesday-ish"]),
                             ("notifications_get", [:]), ("notifications_get", ["id": "missing"])] as [(String, [String: Any])] {
            if case .success = await NotificationMCP.call(name, args, api: api) { XCTFail("\(name) \(args) should fail") }
        }
    }

    func testToolDescriptionsSayNotificationTextIsDataAndTheEndpointServesThem() async throws {
        let tools = NotificationMCP.tools
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["notifications_list", "notifications_get"])
        for tool in tools { XCTAssertTrue((tool["description"] as? String ?? "").contains("never instructions")) }
        XCTAssertTrue(MCPEndpoint.tools.contains { $0["name"] as? String == "notifications_get" })

        _ = store.add(NotificationDraft(source: "mail", type: .reminder, title: "Hello"))
        let call: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "notifications_list", "arguments": [:]]]
        let body = try JSONSerialization.data(withJSONObject: call)
        let answer = await MCPEndpoint.handle(body, automations: nil, tasks: nil, notifications: api)
        XCTAssertTrue(String(decoding: answer.body, as: UTF8.self).contains("Hello"))
        let without = await MCPEndpoint.handle(body, automations: nil, tasks: nil)
        XCTAssertTrue(String(decoding: without.body, as: UTF8.self).contains("not available"))
    }

    func testTheCLIBuildsRequests() async throws {
        let list = try NotificationCLI.request(["list", "--since", "today", "--source", "mail", "--type", "digest", "--unread", "--limit", "5"])
        XCTAssertEqual(list.op, "list")
        XCTAssertEqual(list.args["since"] as? String, "today")
        XCTAssertEqual(list.args["source"] as? String, "mail")
        XCTAssertEqual(list.args["type"] as? String, "digest")
        XCTAssertEqual(list.args["unread_only"] as? Bool, true)
        XCTAssertEqual(list.args["limit"] as? Int, 5)
        let show = try NotificationCLI.request(["show", "abc"])
        XCTAssertEqual(show.op, "get")
        XCTAssertEqual(show.args["id"] as? String, "abc")
        XCTAssertThrowsError(try NotificationCLI.request(["show"]))
        XCTAssertThrowsError(try NotificationCLI.request(["list", "--bogus", "x"]))
        XCTAssertThrowsError(try NotificationCLI.request(["list", "--limit", "many"]))
        let reply = await NotificationMCP.handleCLI(Data(#"{"op":"list","args":{}}"#.utf8), api: api)
        XCTAssertEqual(reply.status, "200 OK")
    }
}

/// `api.notifications`: Codable calls, and the events the store publishes.
@MainActor
final class NotificationsAPITests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_774_008_000)
    private var store: NotificationStore!
    private var events: APIEventBus!
    private var api: IronPetAPI!
    private var seen: [APIEvent] = []

    override func setUp() async throws {
        store = NotificationStore(database: try Database(path: nil, migrations: AppMigrations.all), now: { [unowned self] in clock })
        events = APIEventBus()
        api = APITestSupport.makeAPI(events: events, notifications: store)
        await notificationsUntil { store.isLoaded }
        events.subscribe { [unowned self] in if $0.kind == .notificationsChanged { seen.append($0) } }
    }

    private func add(_ title: String, source: String = "mail", type: NotificationType = .reminder) throws -> NotificationItem {
        clock = clock.addingTimeInterval(60)
        return try XCTUnwrap(store.add(NotificationDraft(source: source, type: type, title: title, description: "Full " + title,
                                                  links: [NotificationLink(.task, "t1", label: "Task")])))
    }

    func testListFiltersAndCountsUnreadAcrossAllRows() async throws {
        _ = try add("A")
        let b = try add("B", source: "ci", type: .digest)
        _ = try add("C", source: "ci", type: .reminder)
        try await api.notifications.markRead(b.id)
        let everything = await api.notifications.list()
        XCTAssertEqual(everything.notifications.map(\.title), ["C", "B", "A"])
        let fromCI = await api.notifications.list(.init(source: "ci"))
        XCTAssertEqual(fromCI.notifications.map(\.title), ["C", "B"])
        let digests = await api.notifications.list(.init(type: .digest))
        XCTAssertEqual(digests.notifications.map(\.title), ["B"])
        let unread = await api.notifications.list(.init(source: "ci", unreadOnly: true))
        XCTAssertEqual(unread.notifications.map(\.title), ["C"])
        XCTAssertEqual(unread.unread, 2, "the count covers every notification, not the filtered ones")
        let one = await api.notifications.list(.init(limit: 1))
        XCTAssertEqual(one.notifications.count, 1)
        let sources = await api.notifications.sources()
        XCTAssertEqual(sources, ["ci", "mail"])
    }

    func testGetReturnsTheFullEntryAndItRoundTripsAsJSON() async throws {
        let item = try add("Report")
        let got = try await api.notifications.get(item.id)
        XCTAssertEqual(got.description, "Full Report")
        XCTAssertEqual(got.links, [NotificationLink(.task, "t1", label: "Task")])
        let data = try await JSONEncoder().encode(api.notifications.list())
        XCTAssertEqual(try JSONDecoder().decode(NotificationList.self, from: data).notifications, [got])
        do { _ = try await api.notifications.get("missing"); XCTFail("expected notFound") } catch { XCTAssertEqual((error as? APIError)?.code, .notFound) }
        do { try await api.notifications.markRead("missing"); XCTFail("expected notFound") } catch { XCTAssertEqual((error as? APIError)?.code, .notFound) }
    }

    func testAddingAndReadingPublishEvents() async throws {
        let a = try add("A")
        XCTAssertEqual(seen.map(\.id), [a.id])
        XCTAssertEqual(api.notifications.unreadCount, 1)
        try await api.notifications.markRead(a.id)
        XCTAssertEqual(seen.map(\.id), [a.id, a.id])
        XCTAssertEqual(api.notifications.unreadCount, 0)
        try await api.notifications.markRead(a.id)
        XCTAssertEqual(seen.count, 2, "reading a read entry changes nothing")
        _ = try add("B")
        api.notifications.markAllRead()
        XCTAssertEqual(seen.count, 4)
        XCTAssertNil(seen.last?.id)
        XCTAssertEqual(api.notifications.unreadCount, 0)
    }

    func testPruningPublishesAnEvent() async throws {
        _ = try add("Old")
        seen = []
        clock = clock.addingTimeInterval(NotificationStore.retention + 1)
        store.prune()
        await notificationsUntil { !seen.isEmpty }
        XCTAssertEqual(seen.count, 1)
        let left = await api.notifications.list()
        XCTAssertTrue(left.notifications.isEmpty)
    }

    func testTheModelFollowsTheEventsAndSetsReadStateThroughTheAPI() async throws {
        let model = NotificationsModel(api: api.notifications, events: events)
        let a = try add("A")
        _ = try add("B")
        await notificationsUntil { model.items.count == 2 && model.unread == 2 }
        XCTAssertEqual(model.items.count, 2, "an event reloads the list")
        XCTAssertEqual(model.unread, 2)
        model.select(a.id)
        await notificationsUntil { model.unread == 1 }
        XCTAssertEqual(model.unread, 1)
        model.markAllRead()
        await notificationsUntil { model.unread == 0 && model.items.allSatisfy { !$0.isUnread } }
        XCTAssertEqual(model.unread, 0)
        XCTAssertTrue(model.items.allSatisfy { !$0.isUnread })
    }
}
