import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetMacServer

/// What turns desktop mode off on the Mac server (S5): a locked screen, a meeting recording, or an app that holds the microphone.
@MainActor
final class DesktopModeQuietTests: XCTestCase {
    private func source(clients: [MicClient], locked: Bool = false, meeting: Bool = false, ignored: [String] = []) -> (DesktopModeQuiet, CallMonitor) {
        let monitor = CallMonitor(detector: CallDetector(source: { [] }, debounce: 0, ownPID: 1, ownBundleID: "ai.ironpet.server"), query: { clients })
        return (DesktopModeQuiet(locked: { locked }, meetingRecording: { meeting }, ignoredMicApps: { ignored }, monitor: monitor), monitor)
    }

    private func polled(_ monitor: CallMonitor, _ source: DesktopModeQuiet) async -> DesktopQuiet? {
        let done = expectation(description: "polled")
        monitor.onPolled = { done.fulfill() }
        _ = source.quiet()
        await fulfillment(of: [done], timeout: 5)
        monitor.onPolled = nil
        return source.quiet()
    }

    func testAnAppHoldingTheMicrophoneIsACall() async {
        let (quiet, monitor) = source(clients: [MicClient(pid: 300, bundleID: "com.google.Chrome.helper")])
        let seen = await polled(monitor, quiet)
        XCTAssertEqual(seen, .call(apps: ["com.google.Chrome"]))
        quiet.stop()
    }

    func testTheDesktopAppsOwnMicrophoneIsNeverACall() async {
        let (quiet, monitor) = source(clients: [MicClient(pid: 300, bundleID: "ai.ironpet.desktop"), MicClient(pid: 301, bundleID: "ai.ironpet.desktop.helper")])
        let seen = await polled(monitor, quiet)
        XCTAssertNil(seen)
        quiet.stop()
    }

    func testAnAppOnTheIgnoredListIsNotACall() async {
        let (quiet, monitor) = source(clients: [MicClient(pid: 300, bundleID: "com.example.dictate")], ignored: ["com.example.dictate"])
        let seen = await polled(monitor, quiet)
        XCTAssertNil(seen)
        quiet.stop()
    }

    func testALockedScreenAndAMeetingComeFirst() async {
        let (locked, lockedMonitor) = source(clients: [MicClient(pid: 300, bundleID: "us.zoom.xos")], locked: true, meeting: true)
        XCTAssertEqual(locked.quiet(), .lockedScreen)
        lockedMonitor.stop()
        let (meeting, meetingMonitor) = source(clients: [MicClient(pid: 300, bundleID: "us.zoom.xos")], meeting: true)
        XCTAssertEqual(meeting.quiet(), .meeting)
        meetingMonitor.stop()
    }
}
