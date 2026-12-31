import IronPetKit
import XCTest

/// The chat background shared with the Mac: drawn on the chat and the other screens, changed from the phone's settings, and a photo
/// uploaded to the Mac. All against the mock server. That the custom image is fetched with the token, and which rows the picker lists and
/// marks, are unit tests (`PetModelTests`, `BackgroundPickerTests`).
final class BackgroundUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!
    /// Launch in dark mode. Set before `pair()`.
    var dark = false

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private func pair() {
        app.launchArguments = ["--reset-credentials", "--stub-photo"] + (dark ? ["--force-dark"] : [])
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        XCTAssertTrue(app.tabBars.buttons["Chat"].appears(timeout: 20))
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func openChat() {
        app.tabBars.buttons["Chat"].tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    private func openSettings() {
        app.tabBars.buttons["More"].tap()
        let row = app.buttons["more-settings"]
        XCTAssertTrue(row.appears(timeout: 10))
        row.tap()
        XCTAssertTrue(app.switches["reminders-paused"].appears(timeout: 20))
    }

    /// The picker sits below the privacy switches, and a form draws only the rows near the screen. Scrolls until the row is hittable.
    private func reveal(_ id: String) {
        scrollUntilHittable(any(id), in: app)
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    // S1
    func testABuiltInPickedOnTheMacShowsInTheChatWithoutReopeningIt() {
        pair()
        openChat()
        XCTAssertTrue(any("chat-background-default").appears(timeout: 20))
        server.pet = RemotePet(name: "Ghost", mood: "idle", badge: 0, tricks: [], background: "paws")
        server.publish(RemoteEvent.settingsChanged)
        XCTAssertTrue(any("chat-background-paws").appears(timeout: 10), "the push is enough, the chat stays open")
    }

    // #943: the Mac session's composer area with its pills (Jump to latest, the running capsule) shows the background, light and dark.
    func testTheComposerPillsSitOverTheBackgroundInLightAndDark() {
        server.pet = RemotePet(name: "Ghost", mood: "idle", badge: 0, tricks: [], background: "paws")
        server.chat.items = (1...30).map { RemoteChatItem(id: "old-\($0)", kind: $0 % 2 == 0 ? "assistant" : "user", date: Date(), text: "Earlier message number \($0)") }
        server.chat.background = [RemoteBackgroundItem(id: "sh-1", kind: "shell", title: "npm run dev", now: "ready on :3000", startedAt: Date().addingTimeInterval(-90),
                                                       outputFile: "/tmp/dev.out", canStop: true, lines: ["ready on :3000"])]
        server.chat.runStarted = Date().addingTimeInterval(-9)
        for scheme in ["light", "dark"] {
            dark = scheme == "dark"
            pair()
            openChat()
            XCTAssertTrue(any("bubble-old-30").appears(timeout: 20))
            server.chat.running = true
            server.chat.state = "running"
            server.publish(RemoteEvent.chatState)
            server.streamChunk(item: "m-stream", "First words. ")
            XCTAssertTrue(any("stop-button").appears(timeout: 10))
            let transcript = any("transcript").firstMatch
            transcript.swipeDown(velocity: .fast)
            transcript.swipeDown(velocity: .fast)
            for index in 1...40 { server.streamChunk(item: "m-stream", "word\(index) ") }
            XCTAssertTrue(any("jump-to-latest").appears(timeout: 10), "Jump to latest shows for a reader who scrolled up")
            XCTAssertTrue(any("background-capsule").exists, "the background work capsule shows")
            attach("composer-pills-paws-\(scheme)")
            app.terminate()
            server.chat.running = false
            server.chat.state = "done"
        }
    }

    // S3
    func testPickingABuiltInInSettingsChangesTheMacAndTheChat() {
        pair()
        openSettings()
        reveal("background-paws")
        any("background-paws").tap()
        waitFor("the phone patches the Mac's chat.background") { self.server.config.chat.background == "paws" }
        XCTAssertTrue(any("screen-background-paws").appears(timeout: 10), "the settings screen draws it too")
        XCTAssertTrue(any("background-paws").isSelected, "the chosen background is marked selected")
        attach("settings-paws-light")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        openChat()
        XCTAssertTrue(any("chat-background-paws").appears(timeout: 10))
    }

    // S4
    func testPickingAPhotoUploadsItToTheMacAndItBecomesTheCustomBackground() {
        pair()
        openSettings()
        reveal("background-photo")
        any("background-photo").tap()
        waitFor("the photo reaches the Mac") { self.server.requests.contains { $0.line == "POST /v1/settings/background" } }
        let upload = server.requests.first { $0.line == "POST /v1/settings/background" }
        XCTAssertEqual(upload?.body.prefix(3).map { $0 }, [0xFF, 0xD8, 0xFF], "a JPEG, as the Mac accepts")
        XCTAssertLessThanOrEqual(upload?.body.count ?? .max, 20 << 20)
        XCTAssertEqual(upload?.headers["authorization"], "Bearer \(server.token)")
        XCTAssertEqual(server.config.chat.background, "custom")
        XCTAssertTrue(any("screen-background-custom").appears(timeout: 20), "the custom image is drawn once the phone has fetched it")
        XCTAssertTrue(any("background-custom").appears(timeout: 10))
        attach("settings-custom-light")
    }

    // S5: the chat and the More tab in dark mode. The Mac then changes the background, and the open chat follows.
    func testTheChatAndMoreShowTheBackgroundInDark() {
        dark = true
        server.pet = RemotePet(name: "Ghost", mood: "idle", badge: 0, tricks: [], background: "chatter")
        pair()
        openChat()
        XCTAssertTrue(any("chat-background-chatter").appears(timeout: 20))
        attach("chat-chatter-dark")
        server.pet = RemotePet(name: "Ghost", mood: "idle", badge: 0, tricks: [], background: "paws")
        server.publish(RemoteEvent.settingsChanged)
        XCTAssertTrue(any("chat-background-paws").appears(timeout: 10))
        attach("chat-paws-dark")
        app.tabBars.buttons["More"].tap()
        XCTAssertTrue(any("screen-background-paws").appears(timeout: 10))
        attach("more-paws-dark")
    }

    // S5: every tab and every More subpage draws the chosen background.
    func testEveryTabShowsTheBackground() {
        server.pet = RemotePet(name: "Ghost", mood: "idle", badge: 0, tricks: [], background: "chatter")
        pair()
        for tab in ["Pet", "Inbox", "Agents", "More"] {
            app.tabBars.buttons[tab].tap()
            XCTAssertTrue(any("screen-background-chatter").appears(timeout: 10), "\(tab) shows the background")
            attach("tab-\(tab)")
        }
        openChat()
        XCTAssertTrue(any("chat-background-chatter").appears(timeout: 10))
        attach("tab-Chat")

        app.tabBars.buttons["More"].tap()
        // The pages of Screen and Settings can cover their own back button, so they are opened from a fresh launch of the paired app.
        for row in ["more-alerts", "more-automations", "more-meetings", "more-settings", "more-screen"] {
            if row == "more-settings" || row == "more-screen" {
                app.terminate()
                app.launchArguments = app.launchArguments.filter { $0 != "--reset-credentials" }
                app.launch()
                app.tabBars.buttons["More"].tap()
            }
            let link = app.buttons[row]
            // A lazy list draws only the rows near the screen, so scroll to the row instead of waiting for it.
            // Coming back, the list may sit scrolled past the row, so go to its top first.
            scrollUntilHittable(app.buttons["more-alerts"], in: app, direction: .down)
            scrollUntilHittable(link, in: app)
            link.tap()
            XCTAssertTrue(any("screen-background-chatter").appears(timeout: 10), "\(row) shows the background")
            attach(row)
            if row == "more-settings" || row == "more-screen" { continue }
            let back = app.buttons["BackButton"]
            XCTAssertTrue(back.becomesHittable(timeout: 5), "\(row) has a back button")
            back.tap()
        }
    }

    // #1392 S6: Settings shows the one server and its status, has no list of paired devices, and asks before it pairs another.
    func testSettingsShowsTheOneServerAndAsksBeforePairingAnother() {
        pair()
        openSettings()
        reveal("pair-another-server")
        XCTAssertTrue(any("server-name").exists)
        XCTAssertTrue(any("server-address").exists)
        let status = any("server-status")
        XCTAssertTrue(status.exists)
        XCTAssertTrue(status.label.contains("Synced") || status.label.contains("Not synced yet"), "the status reads \(status.label)")
        XCTAssertFalse(app.staticTexts["Paired devices"].exists)
        XCTAssertFalse(any("pair-new-device").exists)
        any("pair-another-server").tap()
        XCTAssertTrue(app.buttons["Pair another server"].firstMatch.appears(timeout: 10), "the confirmation asks before it replaces the server")
        app.buttons["Pair another server"].firstMatch.tap()
        XCTAssertTrue(any("pair-device-sheet").appears(timeout: 10))
        app.buttons["pair-device-cancel"].tap()
        XCTAssertTrue(any("server-name").appears(timeout: 10), "Cancel leaves the server as it was")
    }
}
