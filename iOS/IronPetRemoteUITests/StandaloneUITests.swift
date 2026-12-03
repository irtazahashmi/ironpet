import XCTest

/// S1 and S3 in the simulator: the first-launch choice, and the setup that ends in a chat with the phone agent.
final class StandaloneUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--reset-credentials", "--reset-mode", "--force-dark"]
        app.launch()
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    /// Taps Skip and waits for the step named `title`. A tap lost while the step changes is made once more, which is slower CI's
    /// failure and not the app's: the Simulator on a fresh runner swallowed a tap right after a step appeared.
    private func skip(_ app: XCUIApplication, to title: String, file: StaticString = #filePath, line: UInt = #line) {
        let indicator = element(app, "onboarding-indicator")
        for _ in 0..<2 {
            let button = element(app, "onboarding-skip")
            XCTAssertTrue(button.appears(timeout: 10), "a Skip button is on screen", file: file, line: line)
            button.tap()
            if indicator.labelContains(title, timeout: 6) { return }
        }
        XCTFail("skipping did not reach the \(title) step, the indicator reads \(indicator.label)", file: file, line: line)
    }

    func testAFreshInstallOffersBothWays() {
        let app = launch()
        XCTAssertTrue(element(app, "mode-choice-title").appears(timeout: 15))
        XCTAssertTrue(app.buttons["mode-remote"].exists)
        XCTAssertTrue(app.buttons["mode-standalone"].exists)
    }

    func testConnectingToAComputerShowsPairing() {
        let app = launch()
        XCTAssertTrue(app.buttons["mode-remote"].appears(timeout: 15))
        app.buttons["mode-remote"].tap()
        XCTAssertTrue(element(app, "scan-button").appears(timeout: 10))
    }

    func testRunningOnThePhoneWalksTheSetupAndLandsInTheChat() {
        let app = launch()
        XCTAssertTrue(app.buttons["mode-standalone"].appears(timeout: 15))
        app.buttons["mode-standalone"].tap()
        let next = element(app, "onboarding-next")
        XCTAssertTrue(element(app, "onboarding-welcome").appears(timeout: 10))
        XCTAssertTrue(element(app, "onboarding-indicator").label.hasPrefix("Welcome"))
        next.tap()

        // Agent and model: Continue stays off until a key and a model are set.
        XCTAssertTrue(element(app, "chat-key").appears(timeout: 10))
        XCTAssertFalse(next.isEnabled)
        let key = app.secureTextFields["chat-key"]
        key.tap()
        key.typeText("sk-ant-ui-test")
        app.buttons["chat-save-key"].tap()
        XCTAssertTrue(next.isEnabled)
        next.tap()

        // Apps, voice, about you and pet can be skipped, in this order.
        XCTAssertTrue(element(app, "onboarding-indicator").labelContains("Apps", timeout: 10), "the Apps step comes next")
        for title in ["Voice", "About you", "Pet", "Ready"] { skip(app, to: title) }
        next.tap()
        XCTAssertTrue(element(app, "standalone-chat").appears(timeout: 10))
    }
}

/// S11: Settings switches between the two modes and changes the providers, models and app connections.
extension StandaloneUITests {
    func testSettingsChangeTheProviderAndSwitchBackToAComputer() {
        let app = launch()
        app.buttons["mode-standalone"].tap()
        let next = element(app, "onboarding-next")
        XCTAssertTrue(next.appears(timeout: 10)); next.tap()
        let key = app.secureTextFields["chat-key"]
        XCTAssertTrue(key.appears(timeout: 10)); key.tap(); key.typeText("sk-ant-ui-test")
        app.buttons["chat-save-key"].tap()
        next.tap()
        XCTAssertTrue(element(app, "onboarding-indicator").labelContains("Apps", timeout: 10))
        for title in ["Voice", "About you", "Pet", "Ready"] { skip(app, to: title) }
        next.tap()

        XCTAssertTrue(element(app, "standalone-chat").appears(timeout: 15), "the setup ends in the chat")
        let menu = app.buttons["standalone-menu"].firstMatch
        XCTAssertTrue(menu.appears(timeout: 10), "the chat menu is on screen")
        // On the CI runner a plain tap() on a toolbar menu fails with "failed to scroll to visible" (kAXErrorCannotComplete), as in
        // PhaseFourUITests. A tap at the button's centre does not scroll first.
        menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["standalone-settings-button"].appears(timeout: 10), "the menu lists Settings")
        app.buttons["standalone-settings-button"].tap()
        XCTAssertTrue(element(app, "standalone-settings").appears(timeout: 10))
        XCTAssertTrue(element(app, "settings-chat-provider").exists)
        XCTAssertTrue(element(app, "settings-chat-model").exists)
        XCTAssertTrue(element(app, "composio-sign-in").exists, "app connections are in Settings")
        app.buttons["settings-switch-to-remote"].tap()
        XCTAssertTrue(element(app, "scan-button").appears(timeout: 10), "a computer connection shows the pairing screen")
    }
}

/// The pet step of the phone's setup: pick a pet and name it, and the chat carries the name.
extension StandaloneUITests {
    func testThePetStepPicksAPetAndNamesIt() {
        let app = launch()
        app.buttons["mode-standalone"].tap()
        let next = element(app, "onboarding-next")
        XCTAssertTrue(next.appears(timeout: 10)); next.tap()
        let key = app.secureTextFields["chat-key"]
        XCTAssertTrue(key.appears(timeout: 10)); key.tap(); key.typeText("sk-ant-ui-test")
        app.buttons["chat-save-key"].tap()
        next.tap()
        XCTAssertTrue(element(app, "onboarding-indicator").labelContains("Apps", timeout: 10))
        for title in ["Voice", "About you", "Pet"] { skip(app, to: title) }
        XCTAssertTrue(element(app, "pet-mochi").appears(timeout: 10), "the built-in pets are offered")
        element(app, "pet-mochi").tap()
        let name = app.textFields["pet-name"]
        name.tap(); name.clearAndType("Pip"); name.typeText("\n")
        next.tap()
        XCTAssertTrue(element(app, "onboarding-indicator").labelContains("Ready", timeout: 10))
        next.tap()
        XCTAssertTrue(element(app, "standalone-chat").appears(timeout: 10))
        XCTAssertTrue(app.navigationBars["Pip"].appears(timeout: 5), "the chat is titled with the pet's name: \(app.navigationBars.allElementsBoundByIndex.map(\.identifier))")
    }
}

extension XCUIElement {
    fileprivate func clearAndType(_ text: String) {
        let current = (value as? String) ?? ""
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
    }
}
