import XCTest

/// #704 S1, S5 and S8 in the simulator: a fresh install shows the tabs with no choice to make, and the phone's key, model and pairing
/// are in Settings.
final class StandaloneUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--reset-credentials", "--force-dark"] + extra
        app.launch()
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    /// Keeps a screenshot of the current screen with the test result.
    private func attachScreenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openSettings(_ app: XCUIApplication) {
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.appears(timeout: 15))
        more.tap()
        let row = app.buttons["more-settings"]
        XCTAssertTrue(row.appears(timeout: 10), "More lists Settings")
        row.tap()
        XCTAssertTrue(element(app, "standalone-settings").appears(timeout: 10))
    }

    /// S1: the five tabs show at once. There is no mode choice, and the first tab pairs a computer.
    func testAFreshInstallShowsTheTabsWithNoChoice() {
        let app = launch()
        for name in ["Pet", "Chat", "Inbox", "Agents", "More"] {
            XCTAssertTrue(app.tabBars.buttons[name].appears(timeout: 15), "the \(name) tab shows")
        }
        XCTAssertFalse(element(app, "mode-choice-title").exists)
        XCTAssertTrue(element(app, "scan-button").appears(timeout: 10), "the Pet tab offers to pair a computer")
        attachScreenshot(app, "1 Fresh install")
    }

    /// S1 and S8: Settings offers to pair a computer and to add the phone agent's key and model, and has the demo.
    func testSettingsOffersAPairingAKeyAndAModel() {
        let app = launch()
        openSettings(app)
        XCTAssertTrue(element(app, "pair-new-device").exists || app.buttons["pair-new-device"].appears(timeout: 5), "Settings pairs a computer")
        XCTAssertTrue(element(app, "demo-button").exists, "Settings has the demo")
        XCTAssertTrue(app.switches["phone-agent-toggle"].exists, "Settings has the phone agent switch")
        app.switches["phone-agent-toggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        for _ in 0..<4 where !element(app, "settings-chat-key").exists { app.swipeUp() }
        XCTAssertTrue(element(app, "settings-chat-provider").exists)
        XCTAssertTrue(element(app, "settings-chat-key").exists)
        XCTAssertTrue(element(app, "settings-chat-model").exists)
        for _ in 0..<4 where !element(app, "composio-sign-in").exists { app.swipeUp() }
        XCTAssertTrue(element(app, "composio-sign-in").appears(timeout: 5), "app connections are in Settings")
        attachScreenshot(app, "2 Settings")
    }

    /// Pairing from the phone: Settings lists the Macs found on the network and, for one that is not found, takes an address.
    func testPairAComputerListsMacsAndTakesAnAddress() {
        let app = launch()
        openSettings(app)
        let row = app.buttons["pair-new-device"]
        XCTAssertTrue(row.appears(timeout: 5))
        row.tap()
        XCTAssertTrue(element(app, "pair-device-sheet").appears(timeout: 10))
        // The first search for Macs makes iOS ask for Local Network access. Refusing it leaves the list empty, which is what this checks.
        let refuse = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
        if refuse.waitForExistence(timeout: 5) { refuse.tap() }
        XCTAssertTrue(element(app, "found-macs-empty").appears(timeout: 10), "no Mac announces itself in the simulator, so the list says it is looking")
        XCTAssertTrue(element(app, "scan-button").exists, "scanning the Mac's code still works")
        XCTAssertTrue(element(app, "pair-enter-address").appears(timeout: 5))
        element(app, "pair-enter-address").tap()
        let field = app.textFields["pair-address-field"]
        XCTAssertTrue(field.appears(timeout: 5))
        field.tap()
        field.typeText("two words")
        app.buttons["pair-address-continue"].tap()
        XCTAssertTrue(element(app, "ask-failed").appears(timeout: 5), "an address with a space is refused with a reason")
        attachScreenshot(app, "Pair a computer")
    }

    /// The old setup steps are in Settings under the phone agent: Apps, Voice, About you and Pet. Naming the pet titles the chat.
    func testSettingsHoldTheOldSetupStepsAppsVoiceAboutYouAndPet() {
        let app = launch()
        turnOnPhoneAgent(app)
        for _ in 0..<6 where !element(app, "composio-sign-in").exists { app.swipeUp() }
        XCTAssertTrue(element(app, "composio-sign-in").exists, "Apps (Composio) are in Settings")
        for _ in 0..<6 where !element(app, "voice-model-picker").exists { app.swipeUp() }
        XCTAssertTrue(element(app, "voice-model-picker").exists, "Voice is in Settings")
        XCTAssertTrue(element(app, "voice-spoken-replies").exists)
        XCTAssertTrue(element(app, "voice-language").exists)
        for _ in 0..<6 where !element(app, "pet-mochi").exists { app.swipeUp() }
        XCTAssertTrue(element(app, "pet-mochi").exists, "the pets are offered in Settings")
        element(app, "pet-mochi").tap()
        let name = app.textFields["pet-name"]
        // The list is lazy and the Meeting processing section above the pets makes it longer, so the name field is off screen on a
        // smaller phone until the list is scrolled to it.
        for _ in 0..<6 where !name.exists { app.swipeUp() }
        XCTAssertTrue(name.appears(timeout: 5))
        name.tap()
        name.press(forDuration: 1.0)
        if app.menuItems["Select All"].waitForExistence(timeout: 2) { app.menuItems["Select All"].tap() }
        name.typeText("Pip\n")
        for _ in 0..<12 where !element(app, "about-you-save").exists { app.swipeUp() }
        XCTAssertTrue(element(app, "about-you-save").exists, "About you is in Settings")
        element(app, "about-you-save").tap()
        XCTAssertTrue(element(app, "about-you-saved").appears(timeout: 5), "saving says how many answers went to memory")
        attachScreenshot(app, "Settings setup steps")
        let chatTab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(chatTab.appears(timeout: 5))
        chatTab.tap()
        let titled = app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS 'Pip'")).firstMatch
        if !titled.appears(timeout: 5) { chatTab.tap() }
        XCTAssertTrue(titled.appears(timeout: 10), "the chat is titled with the pet's name")
    }

    /// The phone agent is off on a fresh install and turns on in Settings.
    private func turnOnPhoneAgent(_ app: XCUIApplication) {
        openSettings(app)
        let toggle = app.switches["phone-agent-toggle"]
        XCTAssertTrue(toggle.appears(timeout: 10), "Settings has the phone agent switch")
        XCTAssertEqual(toggle.value as? String, "0", "the phone agent starts off")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(element(app, "settings-chat-key").appears(timeout: 5), "the key and model show once it is on")
    }

    /// S5 and S8: the phone agent is off until turned on. Without a key a phone session says it needs one, and the notice opens Settings.
    func testAPhoneSessionWithoutAKeyLinksToSettings() {
        let app = launch()
        turnOnPhoneAgent(app)
        app.tabBars.buttons["Chat"].tap()
        XCTAssertTrue(element(app, "chat-notice").appears(timeout: 10))
        attachScreenshot(app, "3 Chat without a key")
        app.buttons["standalone-open-settings"].tap()
        XCTAssertTrue(element(app, "standalone-settings").appears(timeout: 10), "the link opens Settings")
    }

    /// #793 S1: with a computer paired, turning on the phone agent asks for no pet, and Settings shows the computer's pet.
    func testAPairedPhoneAsksForNoPet() {
        let app = XCUIApplication()
        app.launchArguments = ["--preview-sessions", "--preview-settings", "--preview-mac-pet", "bunny:Bunny"]
        app.launch()
        let toggle = app.switches["phone-agent-toggle"]
        XCTAssertTrue(toggle.appears(timeout: 20), "Settings has the phone agent switch")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(element(app, "settings-chat-key").appears(timeout: 5), "the key and model show once it is on")
        for _ in 0..<6 where !element(app, "shared-pet-name").exists { app.swipeUp() }
        XCTAssertTrue(element(app, "shared-pet-name").exists, "Settings shows the computer's pet")
        XCTAssertFalse(element(app, "pet-name").exists, "no pet is asked for")
        XCTAssertFalse(element(app, "pet-mochi").exists, "no pet is offered")
    }

    /// #796 S2: the sheet after a first sync lists what came from the computer and what was merged, in full, and Done closes it.
    func testTheSummaryOfTheFirstSyncShowsEveryRowAndClosesWithDone() {
        let app = XCUIApplication()
        app.launchArguments = ["--preview-sessions", "--preview-pairing-summary"]
        app.launch()
        XCTAssertTrue(element(app, "pairing-summary-sheet").appears(timeout: 20), "the sheet opens after the first sync")
        XCTAssertTrue(app.staticTexts["18 inbox items"].exists)
        XCTAssertTrue(app.staticTexts["the pet"].isHittable, "the merged rows are visible without scrolling")
        attachScreenshot(app, "pairing summary")
        app.buttons["pairing-summary-done"].tap()
        XCTAssertTrue(app.buttons["pairing-summary-done"].waitForNonExistence(timeout: 5), "Done closes it")
    }

    /// The tabs that only a computer can fill say so, and Inbox and Memory work on the phone.
    func testScreensOfAComputerSayThatAndInboxAndMemoryRunOnThePhone() {
        let app = launch()
        app.tabBars.buttons["Agents"].tap()
        XCTAssertTrue(element(app, "pair-computer-button").appears(timeout: 10), "Agents asks for a computer")
        app.tabBars.buttons["Inbox"].tap()
        XCTAssertTrue(app.navigationBars["Inbox"].appears(timeout: 10), "the Inbox opens on the phone's own data")
        app.tabBars.buttons["More"].tap()
        app.buttons["more-memory"].tap()
        XCTAssertTrue(app.navigationBars["Memory"].appears(timeout: 10), "Memory opens on the phone's own data")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["more-automations"].tap()
        XCTAssertTrue(element(app, "local-automations-notice").appears(timeout: 10), "Automations open read-only on the phone's synced copy")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["more-alerts"].appears(timeout: 10))
        app.buttons["more-alerts"].tap()
        XCTAssertTrue(element(app, "pair-computer-button").appears(timeout: 10), "Alerts need a computer")
    }
}
