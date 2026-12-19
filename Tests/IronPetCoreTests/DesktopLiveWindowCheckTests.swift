import XCTest
@testable import IronPetCore

/// Part AX: the helper acts on any page except the kept rules, and nothing it stores names a page the capture rule would refuse.
final class DesktopLiveWindowCheckTests: XCTestCase {
    private let chrome = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 10)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func check(_ url: String?, title: String? = "Page", app: CaptureApp? = nil, privacy: CapturePrivacy = CapturePrivacy()) -> CaptureSkip? {
        DesktopLiveWindowCheck.check(privacy: privacy, app: app ?? chrome, title: title, url: url, now: now)
    }

    // S542
    func testEveryPageAddressIsAllowedAndAnUnreadableAddressToo() {
        for url in ["file:///Users/me/tetris.html", "chrome://settings", "about:blank", "data:text/html,hi", "devtools://devtools/bundled/inspector.html",
                    "chrome-extension://abc/popup.html", "view-source:https://example.com", "blob:https://example.com/1", "https://example.com/a",
                    "http://localhost:3000", "not a url"] {
            XCTAssertNil(check(url), url)
        }
        XCTAssertNil(check(nil), "an address that cannot be read")
    }

    func testTheKeptRulesStillRefuse() {
        XCTAssertEqual(check("https://my.1password.com/vaults"), .deniedHost("my.1password.com"))
        XCTAssertEqual(check("https://pass.proton.me"), .deniedHost("pass.proton.me"))
        XCTAssertEqual(check("https://example.com", title: "News (Incognito)"), .privateWindow)
        XCTAssertEqual(check(nil, title: "Private Browsing"), .privateWindow)
        XCTAssertEqual(check("https://example.com", app: CaptureApp(bundleId: "com.1password.1password", name: "1Password", pid: 1)), .deniedApp("com.1password.1password"))
        let paused = CapturePrivacy()
        paused.pause(for: 600, now: now)
        XCTAssertEqual(check("file:///x", privacy: paused), .paused)
        let locked = CapturePrivacy()
        locked.setScreenLocked(true)
        XCTAssertEqual(check("file:///x", privacy: locked), .locked)
        let excluded = CapturePrivacy()
        excluded.setExcluded(["com.google.Chrome"])
        XCTAssertEqual(check("file:///x", privacy: excluded), .deniedApp("com.google.Chrome"))
    }

    // S543: the capture rules are left as they are.
    func testTheCaptureRulesStayAsTheyWere() {
        let refused: [String: CaptureSkip] = [
            "file:///Users/me/tetris.html": .unsafeURL, "data:text/html,hi": .unsafeURL, "blob:https://example.com/1": .unsafeURL,
            "about:blank": .unsafeURL, "chrome://settings": .unsafeURL, "devtools://devtools/x": .unsafeURL, "chrome-extension://abc/p.html": .unsafeURL,
            "view-source:https://example.com": .unsafeURL, "https:///nohost": .unsafeURL, "https://my.1password.com/a": .deniedHost("my.1password.com"),
        ]
        for (url, skip) in refused { XCTAssertEqual(CaptureFloor.checkURL(bundleId: "com.google.Chrome", raw: url), skip, url) }
        XCTAssertNil(CaptureFloor.checkURL(bundleId: "com.google.Chrome", raw: "https://example.com/a"))
        let read = WindowRead(app: chrome, title: "Page", url: nil, root: AXNode(role: "Window"))
        XCTAssertEqual(CapturePrivacy().check(read, now: now), .unsafeURL, "a browser window with no readable address is refused by capture")
    }

    // S544: no helper code calls the storing rules.
    func testNoHelperCodeCallsTheStoringRules() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folders = ["Sources/IronPetCore/Desktop", "Sources/IronPet/Desktop"].map { root.appendingPathComponent($0) }
        let allowed: Set<String> = ["DesktopPageRedaction.swift"]
        var offenders: [String] = []
        for folder in folders {
            guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" && !allowed.contains(url.lastPathComponent) {
                let text = try String(contentsOf: url, encoding: .utf8)
                for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") && (line.contains("CaptureFloor.checkURL") || line.contains("privacy.check(") || line.contains("CapturePrivacy.check(")) {
                    offenders.append("\(url.lastPathComponent):\(number + 1)")
                }
            }
        }
        XCTAssertEqual(offenders, [])
    }

    // S548
    func testRedactionReplacesAddressesAndLocalPaths() {
        let redact = DesktopPageRedaction.redact
        XCTAssertEqual(redact("clicked in file:///Users/me/tetris.html now"), "clicked in a browser page now")
        XCTAssertEqual(redact("opened chrome://settings/passwords"), "opened a browser page")
        XCTAssertEqual(redact("at https://example.com/a?b=1 done"), "at a browser page done")
        XCTAssertEqual(redact("saved /Users/me/Projects/x.html and /Volumes/Disk/a b"), "saved a browser page and a browser page b")
        XCTAssertEqual(redact("javascript:alert(1)"), "a browser page")
        XCTAssertEqual(redact("pressed the Play button"), "pressed the Play button")
    }

    func testNotStorableFollowsTheCaptureRule() {
        let privacy = CapturePrivacy()
        func notStorable(_ url: String?, _ app: CaptureApp? = nil, title: String? = "Page") -> Bool {
            DesktopPageRedaction.notStorable(privacy: privacy, app: app ?? chrome, title: title, url: url, now: now)
        }
        XCTAssertTrue(notStorable("file:///Users/me/a.html"))
        XCTAssertTrue(notStorable("chrome://settings"))
        XCTAssertTrue(notStorable(nil), "a browser window without a readable address")
        XCTAssertTrue(notStorable("https://example.com", title: "x (Incognito)"))
        XCTAssertFalse(notStorable("https://example.com/a"))
        XCTAssertFalse(notStorable(nil, CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 2)), "a native app has no address")
    }

    // S551: one wording for each kept rule.
    func testEachKeptRuleSaysWhyInPlainWords() {
        let words = DesktopLiveWindowCheck.words
        XCTAssertEqual(words(.deniedHost("my.1password.com"), chrome), "This is a password manager site; the helper does not read it.")
        XCTAssertEqual(words(.privateWindow, chrome), "This is a private browser window; the helper does not read it.")
        XCTAssertEqual(words(.deniedApp("com.1password.1password"), CaptureApp(bundleId: "com.1password.1password", name: "1Password", pid: 1)),
                       "1Password is a password manager; the helper does not read it.")
        XCTAssertEqual(words(.deniedApp("com.example.notes"), CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 1)),
                       "Notes is excluded in Settings > Screen.")
        XCTAssertEqual(words(.paused, chrome), "Screen reading is paused.")
        XCTAssertEqual(words(.locked, chrome), "The screen is locked.")
        for skip in [CaptureSkip.deniedHost("x.com"), .privateWindow, .paused, .locked] {
            XCTAssertFalse(words(skip, chrome).contains("deny list"))
            XCTAssertFalse(words(skip, chrome).contains("may store"))
        }
    }
}

@MainActor
final class DesktopPageNotStoredAgentTests: XCTestCase {
    private func facts(notStorable: Bool) -> DesktopFrameFacts {
        var facts = DesktopFrameFacts(app: "Google Chrome", origin: .stream, brightness: nil, painted: .no, paintedShare: 0)
        facts.pageNotStorable = notStorable
        return facts
    }

    /// S547: no frame is written for a page the capture rule would refuse, the Helper log says why, and no log or activity line holds the address.
    func testAFrameOfANotStorablePageIsNotSavedAndNoLineNamesIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let screen = FakeScreen()
        let frame = facts(notStorable: true)
        screen.screenBlockHook = {
            DesktopScreenBlock(text: "Screen:\nGoogle Chrome", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800),
                               log: [frame.logLine, "Front window file:///Users/me/Projects/tetris.html read"], frame: frame)
        }
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "Played file:///Users/me/Projects/tetris.html", "check": "The board shows it.", "outcome": "done"])]]) }
        agent.frameSaver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89]) })
        var lines: [String] = []
        agent.writeLog = { lines.append($0) }
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming(), gate: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "no PNG and no JSON")
        XCTAssertTrue(lines.contains("Frame not saved: page not storable."), "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains("/Users/") || $0.contains("file://") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.contains("a browser page") }, "\(lines)")
        let entry = try XCTUnwrap(agent.activity.entries(at: Date()).first)
        XCTAssertFalse((entry.actions + [entry.summary]).contains { $0.contains("/Users/") || $0.contains("file://") }, "\(entry)")
    }

    func testAStorablePageIsSavedAsBefore() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let screen = FakeScreen()
        let frame = facts(notStorable: false)
        screen.screenBlockHook = {
            DesktopScreenBlock(text: "Screen:\nGoogle Chrome", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800),
                               log: [frame.logLine], frame: frame)
        }
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "ok", "check": "The page shows it.", "outcome": "done"])]]) }
        agent.frameSaver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89]) })
        var lines: [String] = []
        agent.writeLog = { lines.append($0) }
        _ = await agent.run(transcript: "open it", timing: DesktopTiming(), gate: nil)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        XCTAssertFalse(lines.contains("Frame not saved: page not storable."))
    }
}
