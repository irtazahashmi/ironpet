import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// #1245 step 3: `GET /v1/automations` reads the device list once, and neither the reads nor the JSON encoding of the reply run on the
/// main thread. The Rust desktop app polls this route every 400 ms.
@MainActor
final class RemoteAutomationRepliesTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Bool] = []
        func add(main: Bool) { lock.withLock { items.append(main) } }
        var all: [Bool] { lock.withLock { items } }
    }

    private func fixture(_ count: Int = 40) -> [Automation] {
        (0..<count).map { n in
            Automation(id: "auto\(n)", name: "Stretch \(n)", enabled: n % 7 != 0,
                       trigger: .init(type: "interval", minutes: Double(30 + n), clock: "wall"),
                       action: .init(type: "bubble", title: "Stretch", body: "Stand up."),
                       host: n % 2 == 0 ? "node_other" : "node_this")
        }
    }

    private func devices() -> SessionDevices {
        SessionDevices(thisNode: "node_this", thisName: "Studio", devices: [], peers: [], tokens: [], named: [], now: Date())
    }

    func testAListAsksForTheDevicesOnceNotOncePerAutomation() async throws {
        let calls = Counter()
        let h = RemoteServerHarness(automations: fixture()) { service in
            service.devices = { calls.add(main: Thread.isMainThread); return SessionDevices(thisNode: "node_this", thisName: "Studio", devices: [], peers: [], tokens: [], named: [], now: Date()) }
        }
        let list = try await RemoteAutomations(api: h.api, device: "dev").list(agentId: nil)
        XCTAssertEqual(list.automations.count, 40)
        XCTAssertEqual(calls.all.count, 1, "one device list for 40 automations")
        _ = try await RemoteAutomations(api: h.api, device: "dev").get("auto1")
        XCTAssertEqual(calls.all.count, 2, "one more for a single automation")
    }

    func testTheReplyKeepsItsJSONInTwoTimeZones() async throws {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        let h = RemoteServerHarness(automations: fixture(), configureAutomations: { $0.devices = { self.devices() } })
        let list = try await RemoteAutomations(api: h.api, device: "dev").list(agentId: nil)
        for zone in ["Europe/Berlin", "Pacific/Auckland"] {
            NSTimeZone.default = TimeZone(identifier: zone)!
            // The route's bytes, and the double encoding the route did before.
            let bytes = try RemoteServer.encode(list)
            let before = try JSONSerialization.data(withJSONObject: RemoteWire.object(list), options: [.sortedKeys, .withoutEscapingSlashes])
            let now = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? NSDictionary)
            let old = try XCTUnwrap(JSONSerialization.jsonObject(with: before) as? NSDictionary)
            XCTAssertEqual(now, old, zone)
            // Dates are UTC on the wire, as `ISO8601DateFormatter()` wrote them.
            let service = h.api.automations
            for item in list.automations {
                let expected = try service.status(item.id, devices: devices()).nextRun
                XCTAssertEqual(item.nextRun, expected)
            }
            let rows = try XCTUnwrap((now["automations"] as? [NSDictionary]))
            let enabled = try XCTUnwrap(rows.first { ($0["id"] as? String) == "auto1" })
            let next = try XCTUnwrap(list.automations.first { $0.id == "auto1" }?.nextRun)
            XCTAssertEqual(enabled["next_run"] as? String, ISO8601DateFormatter().string(from: next), zone)
            XCTAssertTrue((enabled["next_run"] as? String)?.hasSuffix("Z") == true, zone)
        }
    }

    /// The polling run: 20 polls of `/v1/automations` with the main thread watched. `leftover` runs while it waits, as a window an earlier
    /// test left alive would.
    private func pollTwenty(_ h: RemoteServerHarness, during leftover: (() async -> Void)? = nil) async throws {
        // The device list as the app builds it: the tables of the database behind `ChatDevices`. The global stays nil, so other code that
        // reads `ChatDevices.shared` on the main thread, such as a chat window left over from an earlier test, reads nothing here.
        // `now` runs once for each device list the route reads, so the count shows the route read this `ChatDevices` and not a nil global.
        let deviceReads = Counter()
        h.api.automations.readDevices(from: ChatDevices(database: h.database, clients: nil, thisName: { "Studio" },
                                                        now: { deviceReads.add(main: Thread.isMainThread); return Date() }))
        try await h.start()
        let paired = try await h.pairDevice()
        let encodes = Counter()
        RemoteServer.onEncode = { encodes.add(main: Thread.isMainThread) }
        defer { RemoteServer.onEncode = nil }
        var statuses: [Int] = []
        let calls = await MainThreadIOProbe.record {
            for _ in 0..<20 {
                statuses.append((try? await h.request("GET", "/v1/automations", token: paired.token))?.status ?? 0)
                await leftover?()
            }
        }
        XCTAssertEqual(statuses, Array(repeating: 200, count: 20))
        XCTAssertEqual(deviceReads.all.count, 20, "each poll reads the device list of the test's ChatDevices once")
        XCTAssertEqual(calls, [], "polling /v1/automations touched the database on the main thread: \(calls)")
        XCTAssertEqual(encodes.all, Array(repeating: false, count: 20), "the reply is encoded once per request, off the main thread")
        await h.stop()
    }

    func testPollingTwentyTimesReadsNothingOnTheMainThreadAndEncodesOffIt() async throws {
        try await pollTwenty(RemoteServerHarness(automations: fixture()))
    }

    /// The failure of GitHub run 52187466628: the window of a mirrored session that an earlier test left alive reads its device every 10 s
    /// with `ChatDevices.shared?.current()`, and one such read landed in the 3.5 s the polling took on the runner. The route's reads are
    /// the only ones the test counts.
    func testAChatWindowLeftAliveByAnEarlierTestDoesNotCountAsThePollsReads() async throws {
        let saved = ChatViewModel.deviceRefresh
        ChatViewModel.deviceRefresh = .milliseconds(5)
        defer { ChatViewModel.deviceRefresh = saved }
        let directory = ThreadStore.directory
        ThreadStore.directory = FileManager.default.temporaryDirectory.appendingPathComponent("leftover-window-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ThreadStore.directory); ThreadStore.directory = directory }
        let window = ChatHarness(session: ChatSession(restore: false, speech: SpeechPlayer()))
        ThreadStore.save(ChatThread(id: "remote", title: "Remote", workspace: "/tmp/work", updatedAt: Date(), items: [ChatItem(kind: .user("hi"))],
                                    agent: "claude", owner: "other-node"))
        try await window.api.openThread("remote")
        window.model.refreshDevice()
        XCTAssertNotNil(window.model.sessionDevice, "the open thread belongs to another device, so the window keeps reading it")
        try await pollTwenty(RemoteServerHarness(automations: fixture())) { try? await Task.sleep(nanoseconds: 10_000_000) }
        withExtendedLifetime(window) {}
    }

    func testKeepRecordingsComesFromMemoryAfterTheFirstRead() async throws {
        let h = RemoteServerHarness()
        let meetings = h.api.meetings
        meetings.settingsDatabase = h.database
        let calls = MainThreadIOProbe.record { for _ in 0..<100 { _ = meetings.keepRecordings } }
        XCTAssertLessThanOrEqual(calls.count, 1, "100 reads of the setting touched the database \(calls.count) times: \(calls)")
        meetings.keepRecordings = .week
        XCTAssertEqual(meetings.keepRecordings, .week)
        // Another device chose a limit and a sync applied it.
        KeepRecordings.set(.quarter, in: h.database)
        meetings.forgetKeepRecordings()
        XCTAssertEqual(meetings.keepRecordings, .quarter)
    }
}
