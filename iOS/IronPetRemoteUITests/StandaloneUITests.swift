import XCTest

/// #704 S1, S5 and S8 in the simulator: the phone's key, model and pairing are in Settings. That a fresh install shows the tabs with no
/// choice, and that a paired phone asks for no pet, are unit tests (`StandaloneModeTests`).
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

    /// Settings offers to pair a computer, has the demo, and holds the phone agent: its key and model, and the old setup steps Apps, Voice,
    /// About you and Pet. Naming the pet titles the chat.
    func testSettingsHoldTheOldSetupStepsAppsVoiceAboutYouAndPet() {
        let app = launch()
        openSettings(app)
        XCTAssertTrue(app.buttons["pair-new-device"].appears(timeout: 5), "Settings pairs a computer")
        XCTAssertTrue(element(app, "demo-button").exists, "Settings has the demo")
        turnOnPhoneAgent(app)
        XCTAssertTrue(element(app, "settings-chat-provider").exists)
        XCTAssertTrue(element(app, "settings-chat-model").exists)
        scrollUntilHittable(element(app, "composio-sign-in"), in: app)
        attachScreenshot(app, "2 Settings")
        scrollUntilHittable(element(app, "voice-model-picker"), in: app)
        XCTAssertTrue(element(app, "voice-spoken-replies").exists)
        XCTAssertFalse(element(app, "voice-language").exists, "the language is detected, so there is no picker")
        // S4 of #979: the Word list opens from the voice settings, takes a term and removes it again.
        scrollUntilHittable(element(app, "word-list-link"), in: app)
        element(app, "word-list-link").tap()
        let newTerm = app.textFields["word-list-new-term"]
        XCTAssertTrue(newTerm.appears(timeout: 5), "the Word list opens")
        newTerm.tap()
        newTerm.typeText("Langfuse")
        app.buttons["word-list-add"].tap()
        let row = element(app, "word-list-row-langfuse")
        XCTAssertTrue(row.appears(timeout: 5), "the list shows the new term")
        row.swipeLeft()
        let delete = app.buttons["word-list-delete-langfuse"]
        XCTAssertTrue(delete.appears(timeout: 5), "a swipe offers Delete")
        delete.tap()
        XCTAssertTrue(pollUntil(timeout: 5, { !row.exists }), "the list drops the deleted term")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(element(app, "voice-spoken-replies").appears(timeout: 5), "Back returns to Settings")
        scrollUntilHittable(element(app, "pet-mochi"), in: app)
        element(app, "pet-mochi").tap()
        let name = app.textFields["pet-name"]
        // The list is lazy and the Meeting processing section above the pets makes it longer, so the name field is off screen until
        // the list is scrolled to it. It starts under the tab bar, and one swipe carries it past the visible area to under the
        // navigation bar, so this scrolls in short drags instead.
        scrollUntilHittable(name, in: app, fine: true)
        name.tap()
        name.press(forDuration: 1.0)
        if app.menuItems["Select All"].appears(timeout: 2) { app.menuItems["Select All"].tap() }
        name.typeText("Pip\n")
        scrollUntilHittable(element(app, "about-you-save"), in: app)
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
        let toggle = app.switches["phone-agent-toggle"]
        XCTAssertTrue(toggle.appears(timeout: 10), "Settings has the phone agent switch")
        XCTAssertEqual(toggle.value as? String, "0", "the phone agent starts off")
        flip(toggle)
        XCTAssertTrue(element(app, "settings-chat-key").appears(timeout: 5), "the key and model show once it is on")
    }

    /// S5 and S8: the phone agent is off until turned on. Without a key a phone session says it needs one, and the notice opens Settings.
    func testAPhoneSessionWithoutAKeyLinksToSettings() {
        let app = launch()
        openSettings(app)
        turnOnPhoneAgent(app)
        app.tabBars.buttons["Chat"].tap()
        XCTAssertTrue(element(app, "chat-notice").appears(timeout: 10))
        attachScreenshot(app, "3 Chat without a key")
        app.buttons["standalone-open-settings"].tap()
        XCTAssertTrue(element(app, "standalone-settings").appears(timeout: 10), "the link opens Settings")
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
        // Add a task from the bar: the short form opens over the keyboard, a blank title cannot be added, Tomorrow is picked.
        app.buttons["inbox-add-bar"].tap()
        let taskTitle = app.textFields["inbox-add-title"]
        XCTAssertTrue(taskTitle.appears(timeout: 10), "the short form opens with the title ready")
        XCTAssertFalse(app.buttons["inbox-add-save"].isEnabled, "Add task is off while the title is blank")
        taskTitle.typeText("Book a room")
        app.buttons["inbox-add-tomorrow"].tap()
        app.buttons["inbox-add-save"].tap()
        XCTAssertTrue(app.staticTexts["Book a room"].appears(timeout: 10), "the new task is in the list")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'tomorrow'")).firstMatch.exists, "it is under Tomorrow")
        let tick = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'done-'")).firstMatch
        tick.tap()
        XCTAssertTrue(tick.labelContains("Reopen", timeout: 10), "the checkbox crosses the task out")
        tick.tap()
        XCTAssertTrue(tick.labelContains("Mark done", timeout: 10), "a second tap reopens it")
        app.tabBars.buttons["More"].tap()
        app.buttons["more-memory"].tap()
        XCTAssertTrue(app.navigationBars["Memory"].appears(timeout: 10), "Memory opens on the phone's own data")
        // Add a note with a new page title, then edit it from the page: both work with no computer.
        let add = element(app, "memory-add").firstMatch
        XCTAssertTrue(add.appears(timeout: 10), "Memory has an Add button")
        add.tap()
        let title = element(app, "memory-title-field").firstMatch
        XCTAssertTrue(title.appears(timeout: 10), "the Add sheet asks for a page title")
        title.tap()
        title.typeText("Anna")
        let note = element(app, "memory-note-field").firstMatch
        note.tap()
        note.typeText("Likes tea.")
        element(app, "memory-note-save").firstMatch.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'memory-row-' AND label CONTAINS 'Anna'")).firstMatch
        XCTAssertTrue(row.appears(timeout: 10), "the new page is in the list at once")
        row.tap()
        let fact = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'memory-fact-' AND label CONTAINS 'Likes tea.'")).firstMatch
        XCTAssertTrue(fact.appears(timeout: 10), "the page shows the note")
        fact.press(forDuration: 1)
        app.buttons["Edit"].tap()
        let edit = element(app, "memory-note-field").firstMatch
        XCTAssertTrue(edit.appears(timeout: 10), "Edit opens the note")
        edit.tap()
        edit.typeText(" Green.")
        element(app, "memory-note-save").firstMatch.tap()
        let edited = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'memory-fact-' AND label CONTAINS 'Green.'")).firstMatch
        XCTAssertTrue(edited.appears(timeout: 10), "the edited text replaces the old note")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["more-automations"].tap()
        XCTAssertTrue(element(app, "local-automations-notice").appears(timeout: 10), "Automations open read-only on the phone's synced copy")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["more-alerts"].appears(timeout: 10))
        app.buttons["more-alerts"].tap()
        XCTAssertTrue(element(app, "pair-computer-button").appears(timeout: 10), "Alerts need a computer")
    }
}
