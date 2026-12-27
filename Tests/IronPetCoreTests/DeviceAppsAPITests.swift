import Foundation
import XCTest
@testable import IronPetCore

private final class ProbeStub: PermissionProbe, @unchecked Sendable { // Used from one test at a time.
    var statuses: [SystemPermission: PermissionStatus] = [:]
    private(set) var requested: [SystemPermission] = []
    func isApplicable(_ permission: SystemPermission) -> Bool { true }
    func status(_ permission: SystemPermission) async -> PermissionStatus { statuses[permission] ?? .granted }
    func request(_ permission: SystemPermission) async { requested.append(permission) }
}

private final class OpenerStub: URLOpener, @unchecked Sendable { // Used from one test at a time.
    var opened: [URL] = []
    func open(_ url: URL) throws { opened.append(url) }
}

private struct NoAppInfo: AppInfo {
    func owningBundleID(pid: Int32) throws -> String? { nil }
    func displayName(bundleID: String) throws -> String? { nil }
}

@MainActor
final class DeviceAppsAPITests: XCTestCase {
    private let probe = ProbeStub()
    private let opener = OpenerStub()
    private let device = FakeDeviceStore()
    private let state = DeviceAppsStore()

    private func api() -> DeviceAppsAPI {
        DeviceAppsAPI(state: state, device: device, permissions: PermissionsAPI(probe: probe, opener: opener, appInfo: NoAppInfo()))
    }

    private func listed(_ tools: DeviceCalendarTools) async throws -> [String] {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        let reply = await MCPEndpoint.handle(try JSONSerialization.data(withJSONObject: message), automations: nil, tasks: nil, deviceApps: tools)
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        return ((answer["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    // S5
    func testDisconnectingRemindersKeepsTheCalendarToolsAndNeverTouchesRoomSuggestions() async throws {
        let api = api()
        await api.connect(.calendar)
        await api.connect(.reminders)
        let tools = DeviceCalendarTools(store: device, state: state, approver: FakeDeviceApprover())
        var names = try await listed(tools)
        XCTAssertEqual(Set(names.filter { DeviceToolNames.names.contains($0) }), DeviceToolNames.names)

        let before = ConfigStore.shared.config.meetings.suggestRoomRecordings
        api.disconnect(.reminders)
        names = try await listed(tools)
        XCTAssertFalse(names.contains { $0.hasPrefix("reminder") })
        XCTAssertTrue(names.contains("calendar_events") && names.contains("calendar_add"))
        XCTAssertEqual(ConfigStore.shared.config.meetings.suggestRoomRecordings, before, "connecting or disconnecting never changes room suggestions")
        XCTAssertTrue(device.requests.isEmpty, "access was granted already, so nothing was asked")
    }

    func testTheConnectedStateIsNotInConfigSoNoSettingsToolOffersIt() async throws {
        let json = String(decoding: try JSONEncoder().encode(Config()), as: UTF8.self).lowercased()
        XCTAssertFalse(json.contains("deviceapps"))
        XCTAssertFalse(json.contains("thismac"))
        XCTAssertFalse(MCPEndpoint.tools.contains { DeviceToolNames.names.contains($0["name"] as? String ?? "") })
    }

    // S8
    func testTheAgentsOwnRequestForTheMacToolsIsAnsweredWithoutACardButAnotherServersStillAsks() async {
        let session = ChatSession(restore: false)
        let options = [PermissionOption(id: "a", name: "Always", kind: "allow_always"), PermissionOption(id: "o", name: "Once", kind: "allow_once"),
                       PermissionOption(id: "r", name: "No", kind: "reject_once")]
        for tool in DeviceToolNames.names.sorted() {
            var decision: ApprovalDecision?
            var call = ACPToolCall(id: "1", title: "mcp__ironpet__\(tool)", kind: "other")
            call.permissionOptions = options
            session.handlePermission(call) { decision = $0 }
            XCTAssertEqual(decision?.allow, true, tool)
            XCTAssertEqual(decision?.optionID, "o", "allow once, never always: \(tool)")
        }
        XCTAssertTrue(session.approvals.isEmpty, "no card")
        var other = ACPToolCall(id: "2", title: "mcp__other__calendar_add", kind: "other")
        other.permissionOptions = options
        var answered = false
        session.handlePermission(other) { _ in answered = true }
        XCTAssertFalse(answered, "waits for the user")
        XCTAssertEqual(session.approvals.count, 1)
    }

    // S6
    func testConnectWhenMacOSRefusedAsksNothingStaysDisconnectedAndOpensThePane() async throws {
        probe.statuses[.calendars] = .denied
        probe.statuses[.reminders] = .denied
        let api = api()
        let connected = await api.connect(.calendar)
        XCTAssertFalse(connected)
        XCTAssertTrue(device.requests.isEmpty)
        XCTAssertTrue(probe.requested.isEmpty)
        let row = try XCTUnwrap(api.model.rows.first { $0.app == .calendar })
        XCTAssertEqual(row.status, "macOS access is off. Turn it on in System Settings.")
        XCTAssertEqual(row.control, .openSettings)
        XCTAssertEqual(row.buttonIdentifier, "connections.thisMac.calendar.settings")
        api.openSystemSettings(.calendar)
        api.openSystemSettings(.reminders)
        XCTAssertEqual(opener.opened.map(\.absoluteString), ["x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars",
                                                              "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"])
    }

    func testConnectWhenNotAskedYetAsksOnceAndConnectsOnlyWhenGranted() async throws {
        probe.statuses[.calendars] = .notDetermined
        probe.statuses[.reminders] = .notDetermined
        let api = api()
        device.grantsOnRequest = false
        var connected = await api.connect(.calendar)
        XCTAssertFalse(connected)
        XCTAssertEqual(device.requests, [.calendar], "asked once")
        XCTAssertFalse(state.isConnected(.calendar))
        device.grantsOnRequest = true
        probe.statuses[.reminders] = .notDetermined
        connected = await api.connect(.reminders)
        XCTAssertTrue(connected)
        XCTAssertTrue(state.isConnected(.reminders))
        XCTAssertFalse(state.isConnected(.calendar))
    }

    func testConnectWhenGrantedConnectsWithoutAsking() async throws {
        let api = api()
        let connected = await api.connect(.calendar)
        XCTAssertTrue(connected)
        XCTAssertTrue(device.requests.isEmpty)
        let row = try XCTUnwrap(api.model.rows.first { $0.app == .calendar })
        XCTAssertEqual(row.status, "Agents can read and add events")
        XCTAssertEqual(row.control, .disconnect)
        XCTAssertEqual(row.identifier, "connections.thisMac.calendar")
    }

    func testTheRowsModelForEachState() async {
        func rows(_ state: DeviceAppsState, _ status: PermissionStatus) -> [ThisMacModel.Row] {
            ThisMacModel(state: state, statuses: [.calendar: status, .reminders: status]).rows
        }
        XCTAssertEqual(rows(DeviceAppsState(), .granted).map(\.status), ["Not connected", "Not connected"])
        XCTAssertEqual(rows(DeviceAppsState(), .notDetermined).map(\.control), [.connect, .connect])
        XCTAssertEqual(rows(DeviceAppsState(), .restricted).map(\.control), [.none, .none])
        var connected = DeviceAppsState()
        connected.reminders.connected = true
        let revoked = rows(connected, .denied)
        XCTAssertEqual(revoked[1].status, ThisMacModel.accessOff, "connected, but macOS access was turned off since")
        XCTAssertEqual(revoked[1].control, .disconnect)
        XCTAssertEqual(rows(connected, .granted)[1].status, "Agents can read, add and finish reminders")
    }

    func testRemindersHasItsOwnPermissionPane() async {
        XCTAssertEqual(SystemPermission.reminders.paneURL(bundleID: nil).absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")
        XCTAssertTrue(SystemPermission.calendars.purpose.contains("agents"))
    }
}
