import XCTest
@testable import IronPetCore

/// Screen history of another computer: the device on each capture, the search by device, and the privacy rules a client and the
/// server share (`Fixtures/screen-privacy.json`, which the desktop app's tests read too).
final class ScreenDeviceTests: XCTestCase {
    private var store: CaptureStore!
    private let notes = CaptureApp(bundleId: "com.example.notes", name: "Notes")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        store = CaptureFixtures.store()
    }

    // S1
    func testASearchFindsTextFromAnotherComputerAndNamesIt() throws {
        try store.ingest(app: notes, title: "Budget", url: nil, trigger: .idle, lines: ["Quarterly marmalade budget"], device: "Studio", now: t0)
        let hits = store.search("marmalade")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.device, "Studio")
        XCTAssertEqual(store.recent().first?.device, "Studio")
        XCTAssertEqual(store.search("marmalade", device: "studio").count, 1, "a name matches without regard to case")
        XCTAssertEqual(store.search("marmalade", device: "Laptop").count, 0)
        XCTAssertEqual(store.search("marmalade", device: CaptureStore.thisComputer).count, 0)
    }

    func testTheServersOwnCapturesHaveNoDeviceAndMatchThisComputer() throws {
        try store.ingest(app: notes, title: "Budget", url: nil, trigger: .idle, lines: ["Local marmalade note"], now: t0)
        XCTAssertNil(store.search("marmalade").first?.device)
        XCTAssertEqual(store.search("marmalade", device: CaptureStore.thisComputer).count, 1)
        XCTAssertEqual(store.recent(device: "Studio").count, 0)
        XCTAssertEqual(store.recent(device: CaptureStore.thisComputer).count, 1)
    }

    // S6
    func testTheSameAppAndTitleOnTwoComputersAreTwoWindows() throws {
        for device in ["Studio", "Laptop"] {
            let result = try store.ingest(app: notes, title: "Budget", url: nil, trigger: .idle, lines: ["Shared marmalade line"], device: device, now: t0)
            guard case .stored = result else { return XCTFail("\(device) was not stored: \(result)") }
        }
        XCTAssertEqual(Set(store.search("marmalade").compactMap(\.device)), ["Studio", "Laptop"])
        // The same text again on one computer is nothing new there.
        let again = try store.ingest(app: notes, title: "Budget", url: nil, trigger: .idle, lines: ["Shared marmalade line"], device: "Studio", now: t0.addingTimeInterval(5))
        XCTAssertEqual(again, .unchanged)
        let windows = try store.database.read { try $0.rows("SELECT COUNT(*) FROM capture_window") }.first?.first as? Int64
        XCTAssertEqual(windows, 2)
    }

    func testTheTitleMergeOfThirtySecondsStaysOnOneComputer() throws {
        try store.ingest(app: notes, title: "Draft 1", url: nil, trigger: .typingPause, lines: ["one", "two", "three"], device: "Studio", now: t0)
        // A new title with the same lines, seconds later, on another computer must not join the Studio window.
        try store.ingest(app: notes, title: "Draft 2", url: nil, trigger: .typingPause, lines: ["one", "two", "three"], device: "Laptop", now: t0.addingTimeInterval(5))
        let windows = try store.database.read { try $0.rows("SELECT COUNT(*) FROM capture_window") }.first?.first as? Int64
        XCTAssertEqual(windows, 2)
    }

    func testTheChangeListNamesTheComputer() throws {
        let tree = AXNode(role: "Window", children: [AXNode(role: "StaticText", value: "Marmalade order shipped")])
        let (lines, inputs) = CaptureText.read(in: tree)
        try store.ingest(app: notes, title: "Orders", url: nil, trigger: .idle, lines: lines, inputLines: inputs, tree: tree, device: "Studio", now: t0)
        let result = ScreenMCP.call("screen_window", ["since": "2027-01-01T00:00:00Z", "device": "Studio"], store: store, now: Date(timeIntervalSince1970: 1_900_000_000))
        guard case .success(let value) = result, let windows = (value as? [String: Any])?["changes"] as? [[String: Any]] else { return XCTFail("no change list") }
        XCTAssertEqual(windows.first?["device"] as? String, "Studio")
        let other = ScreenMCP.call("screen_window", ["since": "2027-01-01T00:00:00Z", "device": "Laptop"], store: store, now: Date(timeIntervalSince1970: 1_900_000_000))
        guard case .success(let none) = other, let empty = (none as? [String: Any])?["changes"] as? [[String: Any]] else { return XCTFail("no change list") }
        XCTAssertTrue(empty.isEmpty)
    }

    func testTheSearchToolOutputHasTheDeviceOnlyForAnotherComputer() throws {
        try store.ingest(app: notes, title: "Budget", url: nil, trigger: .idle, lines: ["Remote marmalade"], device: "Studio", now: t0)
        try store.ingest(app: notes, title: "Own", url: nil, trigger: .idle, lines: ["Local marmalade"], now: t0)
        guard case .success(let value) = ScreenMCP.call("screen_search", ["query": "marmalade"], store: store), let hits = (value as? [String: Any])?["hits"] as? [[String: Any]] else {
            return XCTFail("no hits")
        }
        XCTAssertEqual(Set(hits.map { $0["device"] as? String ?? "" }), ["Studio", ""])
    }

    // MARK: Privacy shared with the desktop app (S2)

    private struct Fixture: Decodable {
        struct Case: Decodable { var app: String; var title: String; var url: String?; var skip: String? }
        var appFragments: [String]
        var hostPatterns: [String]
        var blockedSchemes: [String]
        var browsers: [String]
        var privateWindowMarkers: [String]
        var cases: [Case]
        struct Windows: Decodable { var apps: [String]; var browsers: [String]; var cases: [Case] }
        var windows: Windows
    }

    private func fixture() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/screen-privacy", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testTheDenyListsAreTheOnesTheDesktopAppReads() throws {
        let fixture = try fixture()
        XCTAssertEqual(CaptureFloor.appFragments, fixture.appFragments)
        XCTAssertEqual(CaptureFloor.hostPatterns, fixture.hostPatterns)
        XCTAssertEqual(CaptureFloor.blockedSchemes.sorted(), fixture.blockedSchemes)
        XCTAssertEqual(CaptureFloor.browsers.sorted(), fixture.browsers)
        XCTAssertEqual(CapturePrivacy.privateWindowMarkers, fixture.privateWindowMarkers)
    }

    func testTheWindowsNamesAreTheOnesTheDesktopAppReads() throws {
        let windows = try fixture().windows
        XCTAssertEqual(CaptureFloor.windowsApps, windows.apps)
        XCTAssertEqual(CaptureFloor.windowsBrowsers, windows.browsers)
    }

    func testTheServerRefusesTheWindowsNamesTheFixtureListsForAClientToo() throws {
        let privacy = CapturePrivacy()
        for item in try fixture().windows.cases {
            let capture = ClientCapture(app: item.app, appName: item.app, title: item.title, url: item.url, trigger: "idle", lines: ["text"], redacted: true)
            let skip = privacy.checkClient(capture)
            switch (item.skip, skip) {
            case (nil, nil), ("deniedApp", .deniedApp?), ("privateWindow", .privateWindow?), ("unsafeURL", .unsafeURL?): break
            default: XCTFail("\(item.app) \(item.title): expected \(item.skip ?? "none"), got \(String(describing: skip))")
            }
        }
    }

    func testTheServerRefusesWhatTheFixtureSaysIsRefused() throws {
        let privacy = CapturePrivacy()
        for item in try fixture().cases {
            let capture = ClientCapture(app: item.app, appName: item.app, title: item.title, url: item.url, trigger: "idle", lines: ["text"], redacted: true)
            let skip = privacy.checkClient(capture)
            switch (item.skip, skip) {
            case (nil, nil), ("deniedApp", .deniedApp?), ("deniedHost", .deniedHost?), ("unsafeURL", .unsafeURL?), ("privateWindow", .privateWindow?): break
            default: XCTFail("\(item.app) \(item.title) \(item.url ?? "-"): expected \(item.skip ?? "none"), got \(String(describing: skip))")
            }
        }
    }

    func testAnExcludedAppOfTheServerIsRefusedForAClientToo() {
        let privacy = CapturePrivacy()
        privacy.setExcluded(["com.example.secret"])
        XCTAssertNotNil(privacy.checkClient(ClientCapture(app: "com.example.secret", appName: "Secret", trigger: "idle", lines: ["x"], redacted: true)))
        privacy.pause(for: 60)
        XCTAssertEqual(privacy.checkClient(ClientCapture(app: "com.example.notes", appName: "Notes", trigger: "idle", lines: ["x"], redacted: true)), .paused)
    }

    func testOneTrailingExeIsIgnoredOnBothSidesOfAComparison() {
        XCTAssertEqual(CaptureFloor.appKey("MSEdge.EXE"), "msedge")
        XCTAssertEqual(CaptureFloor.appKey("a.exe.exe"), "a.exe")
        for id in ["msedge", "msedge.exe", "MSEdge.EXE", "chrome", "chrome.exe"] { XCTAssertTrue(CaptureFloor.isBrowser(id), id) }
        XCTAssertFalse(CaptureFloor.isBrowser("notepad.exe"))
        XCTAssertTrue(CaptureFloor.deniesApp("consent"))
        XCTAssertTrue(CaptureFloor.deniesApp("Consent.exe"))
        XCTAssertFalse(CaptureFloor.deniesApp("notepad.exe"))
        let withSuffix = CapturePrivacy()
        withSuffix.setExcluded(["slack.exe"])
        XCTAssertNotNil(withSuffix.checkApp(CaptureApp(bundleId: "slack", name: "Slack")))
        XCTAssertNotNil(withSuffix.checkApp(CaptureApp(bundleId: "SLACK.EXE", name: "Slack")))
        let without = CapturePrivacy()
        without.setExcluded(["outlook"])
        XCTAssertNotNil(without.checkApp(CaptureApp(bundleId: "outlook.exe", name: "Outlook")))
        XCTAssertNil(without.checkApp(CaptureApp(bundleId: "outlooks.exe", name: "Other")))
    }

    func testAWindowsProgramOnTheNeverCaptureListIsRefusedWithItsExe() {
        let privacy = CapturePrivacy()
        privacy.setExcluded(["secretapp"])
        XCTAssertNotNil(privacy.checkClient(ClientCapture(app: "SecretApp.exe", appName: "Secret App", trigger: "idle", lines: ["x"], redacted: true)))
        XCTAssertNil(privacy.checkClient(ClientCapture(app: "notepad.exe", appName: "Notepad", trigger: "idle", lines: ["x"], redacted: true)))
    }
}
