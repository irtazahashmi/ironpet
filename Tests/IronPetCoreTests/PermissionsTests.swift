import XCTest
@testable import IronPetCore

/// A probe whose statuses the test sets. `request` records the call and, when `grantsOnRequest` is set, grants the permission.
private final class ScriptedPermissionProbe: PermissionProbe, @unchecked Sendable { // Used from one test at a time.
    var statuses: [SystemPermission: PermissionStatus] = [:]
    var applicable = Set(SystemPermission.allCases)
    var grantsOnRequest = false
    private(set) var requested: [SystemPermission] = []
    private(set) var reads = 0

    func isApplicable(_ permission: SystemPermission) -> Bool { applicable.contains(permission) }
    func status(_ permission: SystemPermission) async -> PermissionStatus {
        reads += 1
        return statuses[permission] ?? .granted
    }
    func request(_ permission: SystemPermission) async {
        requested.append(permission)
        if grantsOnRequest { statuses[permission] = .granted }
    }
}

private final class RecordingOpener: URLOpener, @unchecked Sendable { // Used from one test at a time.
    var opened: [URL] = []
    func open(_ url: URL) throws { opened.append(url) }
}

private struct OwnBundleInfo: AppInfo {
    var bundleID: String?
    func owningBundleID(pid: Int32) throws -> String? { bundleID }
    func displayName(bundleID: String) throws -> String? { nil }
}

@MainActor
final class PermissionsTests: XCTestCase {
    private func api(_ probe: ScriptedPermissionProbe, _ opener: RecordingOpener = RecordingOpener(),
                     bundleID: String? = "ai.ironpet.test") -> PermissionsAPI {
        PermissionsAPI(probe: probe, opener: opener, appInfo: OwnBundleInfo(bundleID: bundleID))
    }

    // S1
    func testAScreenRecordingThatIsNotGrantedShowsNotAllowedWithAnAllowButton() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.screenRecording] = .denied
        let rows = await api(probe).refresh()
        let row = rows.first { $0.permission == .screenRecording }
        XCTAssertEqual(row?.statusText, "Not allowed")
        XCTAssertEqual(row?.showsAllow, true)
    }

    // S2
    func testEveryRefreshReadsEveryStatusAgain() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.screenRecording] = .denied
        let api = api(probe)
        let before = await api.refresh()
        XCTAssertEqual(before.first { $0.permission == .screenRecording }?.statusText, "Not allowed")
        probe.statuses[.screenRecording] = .granted // The user grants it in System Settings and comes back.
        let readsBefore = probe.reads
        let after = await api.refresh()
        XCTAssertEqual(after.first { $0.permission == .screenRecording }?.statusText, "Allowed")
        XCTAssertEqual(probe.reads - readsBefore, SystemPermission.allCases.count, "one read for each row")
    }

    // S3
    func testAllowAsksWhenNotAskedYetAndOpensThePaneWhenDenied() {
        for permission in SystemPermission.allCases {
            XCTAssertEqual(permission.allowAction(status: .notDetermined, askedThisRun: false), .ask, permission.title)
            XCTAssertEqual(permission.allowAction(status: .notDetermined, askedThisRun: true), .ask, permission.title)
            for status in [PermissionStatus.granted, .restricted, .unavailable] {
                XCTAssertEqual(permission.allowAction(status: status, askedThisRun: false), .none, "\(permission.title) \(status)")
            }
        }
        for permission in [SystemPermission.microphone, .calendars, .notifications, .automationITerm] {
            XCTAssertEqual(permission.allowAction(status: .denied, askedThisRun: false), .openPane, permission.title)
        }
        for permission in [SystemPermission.accessibility, .screenRecording, .inputMonitoring] {
            XCTAssertEqual(permission.allowAction(status: .denied, askedThisRun: false), .ask, "\(permission.title) first press")
            XCTAssertEqual(permission.allowAction(status: .denied, askedThisRun: true), .openPane, "\(permission.title) later press")
        }
    }

    func testAllowOnANotAskedMicrophoneAsksAndDoesNotOpenSystemSettings() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.microphone] = .notDetermined
        probe.grantsOnRequest = true
        let opener = RecordingOpener()
        let rows = await api(probe, opener).allow(.microphone)
        XCTAssertEqual(probe.requested, [.microphone])
        XCTAssertEqual(opener.opened, [])
        XCTAssertEqual(rows.first { $0.permission == .microphone }?.statusText, "Allowed")
    }

    func testAllowOnADeniedMicrophoneOpensItsPane() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.microphone] = .denied
        let opener = RecordingOpener()
        _ = await api(probe, opener).allow(.microphone)
        XCTAssertEqual(probe.requested, [])
        XCTAssertEqual(opener.opened.map(\.absoluteString), ["x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"])
    }

    func testTheSecondAllowOnABooleanPermissionOpensThePane() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.accessibility] = .denied
        let opener = RecordingOpener()
        let api = api(probe, opener)
        _ = await api.allow(.accessibility)
        XCTAssertEqual(probe.requested, [.accessibility])
        XCTAssertEqual(opener.opened, [])
        _ = await api.allow(.accessibility)
        XCTAssertEqual(probe.requested, [.accessibility], "asks once per run")
        XCTAssertEqual(opener.opened.count, 1)
    }

    func testTheNotificationsPaneNamesTheAppWhenItsBundleIdIsKnown() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.notifications] = .denied
        let opener = RecordingOpener()
        _ = await api(probe, opener, bundleID: "ai.ironpet.test").allow(.notifications)
        XCTAssertEqual(opener.opened.map(\.absoluteString),
                       ["x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=ai.ironpet.test"])
        let bare = SystemPermission.notifications.paneURL(bundleID: nil).absoluteString
        XCTAssertEqual(bare, "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }

    // S4
    func testARestrictedPermissionSaysBlockedAndHasNoAllowButton() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.microphone] = .restricted
        let row = await api(probe).refresh().first { $0.permission == .microphone }
        XCTAssertEqual(row?.statusText, "Blocked by your administrator")
        XCTAssertEqual(row?.showsAllow, false)
    }

    // S5
    func testNoAutomationRowWithoutITerm2() async {
        let probe = ScriptedPermissionProbe()
        probe.applicable.remove(.automationITerm)
        let rows = await api(probe).refresh()
        XCTAssertFalse(rows.contains { $0.permission == .automationITerm })
        XCTAssertEqual(rows.count, SystemPermission.allCases.count - 1)
    }

    func testAutomationWithITerm2ClosedSaysCheckedWhenItIsOpenWithNoButton() async {
        let probe = ScriptedPermissionProbe()
        probe.statuses[.automationITerm] = .unavailable
        let row = await api(probe).refresh().first { $0.permission == .automationITerm }
        XCTAssertEqual(row?.statusText, "Checked when iTerm2 is open")
        XCTAssertEqual(row?.showsAllow, false)
    }

    func testEveryStatusHasAWordAndNoRowForSpeechRecognition() {
        let words = PermissionStatus.allCases.map { PermissionRow(permission: .microphone, status: $0).statusText }
        XCTAssertEqual(words, ["Allowed", "Not allowed", "Not asked yet", "Blocked by your administrator", "Unknown"])
        XCTAssertFalse(SystemPermission.allCases.map(\.rawValue).contains("speechRecognition"))
    }
}
