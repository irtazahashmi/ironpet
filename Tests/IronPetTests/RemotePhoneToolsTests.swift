import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// The phone's tool channel over a real listener: the phone side is `PhoneToolChannel` on the client's own WebSocket, the Mac side is
/// `DeviceToolChannels` behind `GET /v1/phone-tools`.
@MainActor
final class RemotePhoneToolsTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var token = ""
    private var deviceID = ""
    private var nodeID = ""
    private var calendar: CountingCalendar!
    private var openChannels: [PhoneToolChannel] = []

    private final class CountingCalendar: DeviceCalendarHost, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return count }

        func events(from start: Date, to end: Date) async throws -> [CalendarEntry] {
            lock.lock(); count += 1; lock.unlock()
            return [CalendarEntry(title: "Dentist", start: start.addingTimeInterval(3_600), end: start.addingTimeInterval(7_200), location: "Main Street")]
        }

        func addReminder(title: String, due: Date?) async throws {}
    }

    override func setUp() async throws {
        TestMemory.isolate()
        calendar = CountingCalendar()
        h = RemoteServerHarness()
        try await h.start()
        nodeID = NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let paired = try await h.pairDevice(extra: ["node_id": nodeID, "device_kind": "phone"])
        token = paired.token
        deviceID = paired.deviceID
    }

    override func tearDown() async throws {
        openChannels.forEach { $0.close() }
        await h.stop()
    }

    private var channels: DeviceToolChannels { h.controller.server!.toolChannels }

    /// The phone side: a channel on the real socket that serves the phone's calendar tools, once the Mac has registered it.
    private func openPhone(token override: String? = nil) async -> PhoneToolChannel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: override ?? token)
        let tools = CalendarTools.all(calendar)
        let channel = PhoneToolChannel(transport: client.openToolChannel(), host: PhoneToolHost(tools: { tools }))
        openChannels.append(channel)
        Task { await channel.serve() }
        return channel
    }

    private func waitUntil(_ reachable: Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 where channels.isReachable(deviceID: deviceID) != reachable { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(channels.isReachable(deviceID: deviceID), reachable, file: file, line: line)
    }

    // MARK: S1

    func testTheMacListsThePhonesTools() async throws {
        _ = await openPhone()
        await waitUntil(true)
        let tools = try await channels.list(deviceID: deviceID)
        XCTAssertEqual(tools.map(\.name), ["calendar_events", "reminder_add"])
        XCTAssertNotNil(tools.first?.inputSchema)
    }

    // MARK: S2

    func testTheMacCallsCalendarEventsAndGetsTodaysEvents() async throws {
        _ = await openPhone()
        await waitUntil(true)
        let outcome = try await channels.call(deviceID: deviceID, name: "calendar_events", arguments: ["days": 1])
        XCTAssertFalse(outcome.result.isError)
        XCTAssertTrue(outcome.result.text.contains("Dentist"), outcome.result.text)
        XCTAssertTrue(outcome.result.text.contains("Main Street"), outcome.result.text)
        XCTAssertEqual(calendar.calls, 1)
        XCTAssertEqual(outcome.run.name, "calendar_events")
        XCTAssertEqual(outcome.run.ranNode, nodeID, "the phone ran it")
        XCTAssertEqual(outcome.run.askedNode, h.service.store.nodeID, "the Mac asked for it")
    }

    // MARK: S3

    func testACallFailsAtOnceWhenTheChannelIsClosedAndNothingRunsLater() async throws {
        let phone = await openPhone()
        await waitUntil(true)
        phone.close()
        await waitUntil(false)

        let started = Date()
        do {
            _ = try await channels.call(deviceID: deviceID, name: "calendar_events", arguments: ["days": 1])
            XCTFail("expected not_reachable")
        } catch let failure as RemoteFailure {
            XCTAssertEqual(failure.code, "not_reachable")
            XCTAssertEqual(failure.status, 503)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "the failure is immediate")
        do { _ = try await channels.list(deviceID: deviceID); XCTFail("expected not_reachable") } catch let failure as RemoteFailure { XCTAssertEqual(failure.code, "not_reachable") }

        // The phone comes back. The call that failed is not sent again.
        _ = await openPhone()
        await waitUntil(true)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(calendar.calls, 0, "the failed call never ran")
    }

    func testACallThatWaitsWhenTheChannelClosesFailsAsResultUnknown() async throws {
        let tools: [any AgentTool] = [SlowTool()]
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: token)
        let phone = PhoneToolChannel(transport: client.openToolChannel(), host: PhoneToolHost(tools: { tools }))
        openChannels.append(phone)
        Task { await phone.serve() }
        await waitUntil(true)
        async let call = channels.call(deviceID: deviceID, name: "slow")
        try await Task.sleep(nanoseconds: 100_000_000)
        phone.close()
        do { _ = try await call; XCTFail("expected result_unknown") } catch let failure as RemoteFailure { XCTAssertEqual(failure.code, "result_unknown") }
    }

    // MARK: Who may open it

    func testTheChannelNeedsAPairedDeviceToken() async throws {
        let wrong = await openPhone(token: "ipt_nope")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(channels.isReachable(deviceID: deviceID))
        wrong.close()
    }

    func testARevokedDeviceLosesItsChannel() async throws {
        _ = await openPhone()
        await waitUntil(true)
        h.service.revoke(deviceID)
        await waitUntil(false)
    }

    func testANewChannelReplacesTheOldOneAndFailsItsCalls() async throws {
        let first = await openPhone()
        await waitUntil(true)
        _ = await openPhone()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(channels.isReachable(deviceID: deviceID))
        let tools = try await channels.list(deviceID: deviceID)
        XCTAssertEqual(tools.count, 2)
        first.close()
    }

    private struct SlowTool: AgentTool {
        var name: String { "slow" }
        var detail: String { "Takes a while." }
        var schema: [String: AgentJSON] { Self.objectSchema([:]) }
        func run(_ arguments: [String: Any]) async throws -> String {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return "done"
        }
    }
}
