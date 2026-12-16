import XCTest
@testable import IronPetCore

/// "My other window" of an app with exactly two windows is the one not in front, with no question (S126).
final class DesktopOtherWindowTests: XCTestCase {
    private let work = "YouTube - Google Chrome - Aleksandar (xa.epicgames.com)"
    private let grafana = "Epic Grafana [k8s] - Google Chrome - Aleksandar"

    private func listing(_ handle: Int, _ app: String, _ title: String, pid: Int32, front: Bool = false) -> DesktopWindowListing {
        DesktopWindowListing(handle: handle, app: app, bundleId: app == "Google Chrome" ? "com.google.Chrome" : "x.\(app)", title: title, display: 1,
                             front: front, windowID: UInt32(handle * 10), pid: pid)
    }

    /// His Mac: one browser process with two profiles' windows, another process an automation started, and other apps.
    private var mac: [DesktopWindowListing] {
        [listing(1, "Google Chrome", work, pid: 100, front: true), listing(2, "Notes", "Todo", pid: 7), listing(3, "Google Chrome", grafana, pid: 100),
         listing(4, "Google Chrome", "Agent run", pid: 200)]
    }

    func testTheOtherWindowOfTheNamedAppIsTheOneNotInFront() {
        XCTAssertEqual(DesktopWindowList.other(of: "Google Chrome", in: mac), .window(mac[2]))
        XCTAssertEqual(DesktopWindowList.other(of: "chrome", in: mac), .window(mac[2]), "a spoken name is enough")
        XCTAssertEqual(DesktopWindowList.other(of: "com.google.Chrome", in: mac), .window(mac[2]))
    }

    func testWithoutAnAppItIsTheFrontAppsOtherWindow() {
        XCTAssertEqual(DesktopWindowList.other(of: nil, in: mac), .window(mac[2]))
        XCTAssertEqual(DesktopWindowList.other(of: "", in: mac), .window(mac[2]))
    }

    func testOtherProcessesOfTheSameAppDoNotCount() {
        // Three Chrome windows by name, but the front process has two: the automation's window is not "the other one".
        guard case .window(let found) = DesktopWindowList.other(of: "Google Chrome", in: mac) else { return XCTFail("two windows of one process") }
        XCTAssertEqual(found.pid, 100)
    }

    func testMoreOrFewerThanTwoWindowsAsk() {
        var three = mac
        three.append(listing(5, "Google Chrome", "Docs", pid: 100))
        guard case .ask(let many) = DesktopWindowList.other(of: "Google Chrome", in: three) else { return XCTFail("three windows must ask") }
        XCTAssertTrue(many.contains("3 windows") && many.contains("[w5]"), many)
        guard case .ask(let one) = DesktopWindowList.other(of: "Notes", in: mac) else { return XCTFail("one window must ask") }
        XCTAssertTrue(one.contains("only one window"), one)
        guard case .ask(let none) = DesktopWindowList.other(of: "Mail", in: mac) else { return XCTFail("no window must ask") }
        XCTAssertTrue(none.contains("no window"), none)
    }

    func testWhenNeitherWindowIsInFrontItAsks() {
        let behind = [listing(1, "Notes", "Todo", pid: 7, front: true), listing(2, "Google Chrome", work, pid: 100), listing(3, "Google Chrome", grafana, pid: 100)]
        guard case .ask(let reason) = DesktopWindowList.other(of: "Google Chrome", in: behind) else { return XCTFail("which one is not clear") }
        XCTAssertTrue(reason.contains("neither window"), reason)
    }

    func testTheListedTitleKeepsTheWholeTitleWithTheProfile() {
        XCTAssertEqual(mac[0].line, "[w1] Google Chrome - \"\(work)\" (display 1, front)")
        XCTAssertEqual(mac[2].line, "[w3] Google Chrome - \"\(grafana)\" (display 1)")
    }

    func testTwoExactNamesAreAmbiguousAndAPartialNameDoesNotJoinThem() {
        XCTAssertEqual(DesktopNameMatch.resolve("notes", candidates: [["Notes"], ["Notes"], ["Notes Pro"]]), .ambiguous([0, 1]))
    }
}
