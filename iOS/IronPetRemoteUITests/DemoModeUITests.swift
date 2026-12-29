import XCTest

/// Demo mode, as App Review sees it: no Mac, no mock server. The app starts unpaired, "Try the demo" opens every tab with sample data,
/// the buttons answer, and Exit demo goes back to pairing. The screenshots go to the test results.
final class DemoModeUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--reset-credentials", "--fake-voice"]
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func containing(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func openTab(_ name: String) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.appears(timeout: 10), "the \(name) tab exists in the demo")
        tab.tap()
    }

    private func startDemo() {
        app.launch()
        // The demo is a row in Settings, under More.
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.appears(timeout: 20), "the phone's own tabs show")
        attach("pairing")
        more.tap()
        app.buttons["more-settings"].tap()
        let button = app.buttons["demo-button"]
        XCTAssertTrue(button.appears(timeout: 10), "Settings offers the demo")
        button.tap()
        XCTAssertTrue(any("demo-banner").appears(timeout: 10), "the demo says it is a demo")
    }

    /// Opens a screen behind More, checks that `element` shows, and goes back.
    private func visitMore(_ row: String, shows element: String, name: String) {
        app.buttons[row].tap()
        XCTAssertTrue(any(element).appears(timeout: 10), "\(row) shows sample data")
        attach(name)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["more-settings"].appears(timeout: 5), "back on the More list")
    }

    /// A dashboard that asks to run a command shows its request on its screen and a badge in More. Approve clears both.
    func testAPendingDashboardIsApprovedFromThePhone() {
        startDemo()
        openTab("More")
        XCTAssertTrue(any("dashboard-pending-demo-dash-focus").appears(timeout: 10), "the list marks the dashboard that waits")
        attach("dashboard-pending-list")
        app.buttons["dashboard-demo-dash-focus"].tap()
        XCTAssertTrue(any("dashboard-approval").appears(timeout: 10), "the request shows on the dashboard's screen")
        XCTAssertTrue(any("dashboard-approval-title").appears(timeout: 5), "the card has a title")
        XCTAssertTrue(containing("Add dashboard \"Vault\"?").appears(timeout: 5), "it asks what the Mac's sheet asks")
        for text in ["Run commands", "Open terminals", "Prompt the pet", "vault status, vault list, vault sync", "Deny adds the dashboard with none of these."] {
            XCTAssertTrue(containing(text).appears(timeout: 5), "the card shows \(text)")
        }
        XCTAssertTrue(app.buttons["dashboard-deny"].exists)
        attach("dashboard-approval")
        app.buttons["dashboard-approve"].tap()
        XCTAssertTrue(any("dashboard-approval").vanishes(timeout: 10), "Approve ends the request")
        attach("dashboard-approved")
    }

    /// The Terminal card of the demo dashboard: a swipe inside it scrolls its scrollback, output does not pull it down again, and one tap on
    /// the keyboard button of the key bar lowers the keyboard, the extra keys panel and the bar.
    func testTheDashboardTerminalScrollsAndTheKeyboardButtonLowersEverything() {
        startDemo()
        openTab("More")
        app.buttons["dashboard-demo-dash-release"].tap()
        let terminal = any("dashboard-terminal")
        // The dashboard is taller than the screen. Scroll its margin, away from the card, until the card is on screen.
        var tries = 0
        while !(terminal.exists && terminal.isHittable), tries < 6 {
            app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 2.5))
                .press(forDuration: 0.05, thenDragTo: app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -1)))
            tries += 1
        }
        XCTAssertTrue(terminal.waitForExistence(timeout: 10) && terminal.isHittable, "the terminal card is on screen after \(tries) drags")
        func screenText() -> String { (terminal.value as? String) ?? "" }
        func lines() -> [String] { screenText().components(separatedBy: "\n") }
        let footer = "(shift+tab to cycle)"
        func wait(_ seconds: Int, for condition: () -> Bool) {
            var waited = 0
            while !condition(), waited < seconds * 2 {
                Thread.sleep(forTimeInterval: 0.5)
                waited += 1
            }
        }
        /// The demo program draws a box with its footer on the last row, once per screen.
        func assertDrawnOnce(_ context: String) {
            XCTAssertEqual(screenText().components(separatedBy: footer).count - 1, 1, "\(context): one footer, not two: \(lines())")
            XCTAssertEqual(lines().filter { $0.hasPrefix("+") }.count, 1, "\(context): one top border, no doubled rows: \(lines())")
            XCTAssertTrue(lines().last { !$0.isEmpty }?.contains(footer) == true, "\(context): the footer is the last row: \(lines())")
        }

        // The program starts at 120 columns, as if another client sized its terminal. The phone's size arrives and the program
        // redraws 1.5 s later.
        wait(10) { screenText().contains("x") && screenText().contains("120x") }
        XCTAssertTrue(screenText().contains("120x"), "the program first draws for the other client's 120 columns: \(lines())")
        attach("terminal-before-size")
        wait(15) { !screenText().contains("120x") && screenText().contains(footer) }
        XCTAssertFalse(screenText().contains("120x"), "the program redrew for the phone's size: \(lines())")
        assertDrawnOnce("after the phone's size")
        attach("terminal-after-size")

        terminal.swipeDown()
        attach("terminal-scrolled-up")
        XCTAssertTrue(screenText().contains("demo line"), "swiping down shows older lines: \(lines())")
        XCTAssertFalse(screenText().contains(footer), "the footer scrolled out of view")
        var up = 0
        while !screenText().contains(footer), up < 12 {
            terminal.swipeUp()
            up += 1
        }
        XCTAssertTrue(screenText().contains(footer), "swiping up returns to the newest rows")

        terminal.tap()
        XCTAssertTrue(app.keyboards.firstMatch.appears(timeout: 10), "tapping the terminal raises the keyboard")
        // A fresh simulator shows iOS's one-time tip about sliding across the keys over the key bar.
        let tip = app.buttons["Continue"]
        if tip.appears(timeout: 3) { tip.tap() }
        let dismiss = app.buttons["terminal-keyboard-dismiss"]
        XCTAssertTrue(dismiss.appears(timeout: 10), "the key bar has the keyboard button")
        dismiss.press(forDuration: 1.0)
        attach("terminal-extra-keys")
        XCTAssertTrue(app.buttons["terminal-keyboard-dismiss"].exists, "the key bar stays while the extra keys show")
        app.buttons["terminal-keyboard-dismiss"].tap()
        XCTAssertTrue(app.buttons["terminal-keyboard-dismiss"].vanishes(timeout: 10), "one tap lowers the key bar")
        XCTAssertTrue(app.keyboards.firstMatch.vanishes(timeout: 10), "one tap lowers the keyboard and the extra keys")
        // The grid changes with the keyboard, the phone clears its screen and the program redraws for the new size.
        wait(15) { screenText().contains(footer) && !screenText().contains("120x") }
        assertDrawnOnce("after the keyboard went down")
        attach("terminal-keyboard-down")

        terminal.tap()
        XCTAssertTrue(app.keyboards.firstMatch.appears(timeout: 10), "tapping the terminal brings the keyboard back")
    }

    /// A dashboard in a detail state: the back button and the edge swipe go back to its list and keep the dashboard open. In the list the
    /// same gestures leave the dashboard.
    func testTheBackGesturesStepBackInsideADashboardBeforeLeavingIt() {
        startDemo()
        openTab("More")
        for gesture in ["button", "swipe"] {
            app.buttons["dashboard-demo-dash-release"].tap()
            let open = app.buttons["Open the checklist"]
            XCTAssertTrue(open.appears(timeout: 10), "the dashboard opens on its list (\(gesture))")
            open.tap()
            XCTAssertTrue(app.buttons["dashboard-back"].appears(timeout: 10), "the detail has a back button")
            XCTAssertTrue(containing("Release notes are a draft").appears(timeout: 5), "the detail shows")
            if gesture == "button" {
                app.buttons["dashboard-back"].tap()
            } else {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.0, dy: 0.5))
                start.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
            }
            XCTAssertTrue(app.buttons["Open the checklist"].appears(timeout: 10), "back shows the list and the dashboard stays open (\(gesture))")
            XCTAssertFalse(app.buttons["dashboard-back"].exists, "the list uses the system back button")
            attach("dashboard-back-\(gesture)")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(app.buttons["more-settings"].appears(timeout: 5), "from the list the system back leaves the dashboard")
        }

        // A closed checklist row shows no action button. A left swipe opens one row, and its Done runs and closes it (#1125).
        app.buttons["dashboard-demo-dash-release"].tap()
        let notes = app.staticTexts["Release notes"]
        XCTAssertTrue(notes.appears(timeout: 10), "the dashboard opens on its list")
        let doneButtons = app.buttons.matching(identifier: "dashboard-item-action-Done")
        XCTAssertFalse(doneButtons.firstMatch.isHittable, "a closed row shows no action")
        let opened = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Opened '"))
        XCTAssertEqual(opened.count, 0, "no row has been tapped yet")
        notes.swipeLeft()
        let done = doneButtons.firstMatch
        XCTAssertTrue(done.becomesHittable(timeout: 5), "the swipe reveals Done")
        XCTAssertEqual(opened.count, 0, "the swipe did not run the row's tap handler (#1131)")
        XCTAssertEqual(doneButtons.allElementsBoundByIndex.filter(\.isHittable).count, 1, "only the swiped row shows Done")
        attach("dashboard-row-open")
        done.tap()
        XCTAssertTrue(app.staticTexts["Done"].appears(timeout: 10), "the action ran and the badge says Done")
        XCTAssertTrue(done.vanishes(timeout: 5), "the row closed and its button went")
        XCTAssertEqual(opened.count, 0, "Done ran only Done, not the row's tap handler")

        // A finger that touches a row and drags scrolls the dashboard and runs no handler. A tap runs it once (#1131).
        let target = app.staticTexts["Follow-up 3"]
        func bringOnScreen(_ element: XCUIElement) {
            let bar = app.navigationBars.firstMatch
            var tries = 0
            while !(element.exists && element.isHittable), tries < 8 {
                bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 2.5))
                    .press(forDuration: 0.05, thenDragTo: bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -1)))
                tries += 1
            }
            XCTAssertTrue(element.exists && element.isHittable, "\(element) is on screen after \(tries) drags")
        }
        /// Scrolls to the top, where every row of the list is below the navigation bar and the page can still scroll up.
        func scrollToTop() {
            let bar = app.navigationBars.firstMatch
            for _ in 0..<4 {
                bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 2))
                    .press(forDuration: 0.05, thenDragTo: bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 12)))
            }
        }
        /// Touches the middle of `element`, holds for `hold` seconds and drags 300 points up.
        func drag(_ element: XCUIElement, hold: TimeInterval) {
            let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5 - 300 / max(element.frame.height, 1)))
            start.press(forDuration: hold, thenDragTo: end)
        }
        func total() -> Int {
            opened.allElementsBoundByIndex.compactMap { Int($0.label.dropFirst("Opened ".count)) }.reduce(0, +)
        }
        func assertNoTap(_ context: String) {
            Thread.sleep(forTimeInterval: 1.5)
            XCTAssertEqual(total(), 0, "\(context): no handler ran")
        }
        bringOnScreen(target)
        var before = target.frame.minY
        drag(target, hold: 0.5)
        XCTAssertLessThan(target.frame.minY, before, "a press and drag scrolls the dashboard")
        assertNoTap("a press and drag")
        scrollToTop()
        bringOnScreen(target)
        before = target.frame.minY
        drag(target, hold: 0.05)
        XCTAssertLessThan(target.frame.minY, before, "a flick scrolls the dashboard")
        assertNoTap("a flick")
        bringOnScreen(target)
        target.tap()
        XCTAssertTrue(app.staticTexts["Opened 1"].appears(timeout: 10), "a tap runs the row's handler")
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(total(), 1, "a tap runs it once")
        attach("dashboard-row-tapped")

        // A long press on a row with a tooltip opens it and does not tap the row. A touch that drags first scrolls and opens none.
        let tip = app.staticTexts["Two sections are missing."]
        scrollToTop()
        bringOnScreen(notes)
        before = notes.frame.minY
        drag(notes, hold: 0.1)
        XCTAssertFalse(tip.exists, "a drag opens no tooltip")
        // A row scrolled far off screen leaves a lazy list, so it may no longer exist.
        XCTAssertTrue(!notes.exists || notes.frame.minY < before, "a drag on a row with a tooltip scrolls")
        scrollToTop()
        bringOnScreen(notes)
        notes.press(forDuration: 1.0)
        XCTAssertTrue(tip.appears(timeout: 5), "a long press opens the tooltip")
        XCTAssertEqual(total(), 1, "the long press did not tap the row")
        XCTAssertEqual(opened.count, 1, "only Follow-up 3 shows a count, so the long-pressed row was not tapped")
        attach("dashboard-row-tooltip")

        // A row is one button element that holds its texts, so VoiceOver announces it as a button.
        XCTAssertTrue(app.buttons.containing(.staticText, identifier: "Follow-up 3").firstMatch.exists, "a tappable row is a button for VoiceOver")

        // A toned button with a tooltip: a long press opens the tooltip and does not press the button. A tap presses it once.
        func tapOutside() {
            let dismiss = app.otherElements["PopoverDismissRegion"]
            if dismiss.exists { dismiss.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.02)).tap() }
        }
        tapOutside()  // closes the row's tooltip
        let checklist = app.buttons["Open the checklist"]
        scrollToTop()
        bringOnScreen(checklist)
        let buttonTip = app.staticTexts["Shows the full checklist."]
        checklist.press(forDuration: 1.0)
        XCTAssertTrue(buttonTip.appears(timeout: 5), "a long press on a button opens its tooltip")
        XCTAssertTrue(app.staticTexts["Follow-up 3"].exists, "the long press did not press the button, so the list is still shown")
        tapOutside()
        XCTAssertTrue(buttonTip.vanishes(timeout: 5), "a tap outside closes the tooltip")
        bringOnScreen(checklist)
        checklist.tap()
        XCTAssertTrue(app.staticTexts["Release notes are a draft. Two sections are missing."].appears(timeout: 10), "a tap presses the button once and opens the detail")
    }

    func testEveryTabShowsSampleDataAndTheButtonsAnswer() {
        startDemo()

        // Pet
        XCTAssertTrue(any("pet-sprite").appears(timeout: 10))
        XCTAssertTrue(any("pet-mood").labelContains("Needs you", timeout: 10))
        XCTAssertTrue(app.buttons["trick-Wave"].appears(timeout: 10))
        attach("pet")
        app.buttons["trick-Wave"].tap()

        // Inbox
        openTab("Inbox")
        let done = app.buttons["done-demo-in-1"]
        XCTAssertTrue(done.appears(timeout: 10))
        attach("inbox")
        XCTAssertEqual(done.label, "Mark done")
        done.tap()
        XCTAssertTrue(done.labelContains("Reopen", timeout: 10), "the item is crossed out in place and offers Reopen")
        XCTAssertTrue(done.exists, "a ticked item stays in the list until the person leaves the tab")
        attach("inbox-ticked")
        // Swipe left, Date offers the four choices, Tomorrow changes the date without opening the details.
        any("inbox-demo-in-2").swipeLeft()
        XCTAssertTrue(app.buttons["date-demo-in-2"].appears(timeout: 5), "the swipe offers Date")
        app.buttons["date-demo-in-2"].tap()
        XCTAssertTrue(app.buttons["date-tomorrow"].firstMatch.appears(timeout: 5), "Date offers Tomorrow")
        app.buttons["date-tomorrow"].firstMatch.tap()
        XCTAssertFalse(any("inbox-details").exists, "the details did not open")
        // The Add a task bar opens the short form, and Cancel adds nothing.
        app.buttons["inbox-add-bar"].tap()
        XCTAssertTrue(app.textFields["inbox-add-title"].appears(timeout: 10), "the short form opens")
        app.buttons["inbox-add-cancel"].tap()
        XCTAssertTrue(app.buttons["inbox-add-bar"].appears(timeout: 5), "Cancel closes the form")
        // Switching to another tab and back ends the visit. The ticked item is then under Resolved today.
        openTab("Pet")
        openTab("Inbox")
        XCTAssertTrue(done.vanishes(timeout: 10), "the ticked row is gone after the tab switch")
        var resolvedSwipes = 0
        while !any("inbox-resolved").exists, resolvedSwipes < 6 { app.swipeUp(); resolvedSwipes += 1 }
        XCTAssertTrue(any("inbox-resolved").appears(timeout: 10), "Resolved today lists it")

        // Agents
        openTab("Agents")
        XCTAssertTrue(app.staticTexts["agents-section-needs-input"].appears(timeout: 10))
        attach("agents")
        app.buttons["agent-demo-s-needs"].tap()
        XCTAssertTrue(containing("Fix the flaky checkout test").appears(timeout: 10), "the session's detail opens")
        attach("agent-detail")
        // The detail is a lazy list and the sample reply is long, so Ask sits below the fold.
        scrollUntilHittable(app.buttons["ask-agent-button"], in: app)
        app.buttons["ask-agent-button"].tap()
        XCTAssertTrue(app.staticTexts["agent-notice"].appears(timeout: 10))

        // More and everything behind it
        openTab("More")
        XCTAssertTrue(app.buttons["more-alerts"].appears(timeout: 10))
        attach("more")
        visitMore("more-alerts", shows: "dismiss-demo-al-ci", name: "alerts")
        visitMore("more-automations", shows: "automation-demo-ci", name: "automations")
        visitMore("more-meetings", shows: "meeting-demo-m-release", name: "meetings")
        visitMore("more-memory", shows: "memory-row-page_demo01", name: "memory")
        visitMore("more-screen", shows: "screen-status", name: "screen")
        app.buttons["more-settings"].tap()
        XCTAssertTrue(app.buttons["demo-exit-settings"].appears(timeout: 10), "Settings offers the way out")
        attach("settings")

        // Chat last, because the keyboard stays up after a send and covers the tab bar: allow the waiting command, then send a message.
        openTab("Chat")
        let allow = app.buttons["allow-demo-approval-1"]
        XCTAssertTrue(allow.appears(timeout: 10), "the chat has an approval to answer")
        attach("chat")

        // The demo chat's widget reply: VoiceOver reads its title and the toggle by its label, and the Mac's answer flips it.
        let transcript = app.descendants(matching: .any)["transcript"]
        let widgetTitle = app.staticTexts["widget-title-demo-c-4w"]
        var swipes = 0
        while !widgetTitle.isHittable, swipes < 8 { transcript.swipeDown(); swipes += 1 }
        XCTAssertTrue(widgetTitle.isHittable, "the widget card is in the chat after \(swipes) swipes")
        XCTAssertEqual(widgetTitle.label, "Test runners compared")
        let sortToggle = app.switches["Fastest first"]
        XCTAssertTrue(sortToggle.appears(timeout: 5), "the toggle is read by its label")
        XCTAssertEqual(sortToggle.value as? String, "0")
        flip(sortToggle)
        XCTAssertEqual(sortToggle.value as? String, "1", "the toggle is on after the tap")
        XCTAssertTrue(app.staticTexts["Vitest"].appears(timeout: 5), "the sorted table is still drawn")
        swipes = 0
        while !allow.isHittable, swipes < 8 { transcript.swipeUp(); swipes += 1 }

        allow.tap()
        XCTAssertTrue(allow.vanishes(timeout: 10))
        XCTAssertTrue(containing("checkout tests pass").appears(timeout: 15), "allowing runs the tests and the agent replies")
        let input = app.textViews["chat-input"]
        XCTAssertTrue(input.appears(timeout: 10))
        input.tap()
        input.typeText("Hello Ghost")
        app.buttons["send-button"].tap()
        XCTAssertTrue(containing("This is the demo").appears(timeout: 15), "a sent message gets a reply")
        attach("chat-reply")

        // Exit from the strip: back to pairing.
        app.buttons["demo-exit"].tap()
        XCTAssertTrue(app.buttons["scan-button"].appears(timeout: 10), "Exit demo goes back to pairing")
        XCTAssertFalse(any("demo-banner").exists)
        XCTAssertTrue(app.tabBars.buttons["More"].exists, "the demo can start again from Settings")
    }

    func testTheDemoInDarkModeAndExitFromTheDeviceSheet() {
        app.launchArguments.append("--force-dark")
        startDemo()
        XCTAssertTrue(any("pet-sprite").appears(timeout: 10))
        // The sprite sheet decodes after the first read, and the mood line shows once the pet has loaded. Shoot after both.
        XCTAssertTrue(any("pet-mood").appears(timeout: 10), "the pet has loaded")
        attach("pet-dark")
        // What each tab shows once its sample data has loaded, so the screenshot is never of a half-drawn screen.
        let loaded: [(tab: String, marker: XCUIElement)] = [
            ("Chat", app.textViews["chat-input"]),
            ("Inbox", app.buttons["done-demo-in-1"]),
            ("Agents", app.staticTexts["agents-section-needs-input"]),
            ("More", app.buttons["more-alerts"]),
        ]
        for (tab, marker) in loaded {
            openTab(tab)
            XCTAssertTrue(marker.appears(timeout: 10), "the \(tab) tab shows its sample data")
            attach("\(tab.lowercased())-dark")
        }
        openTab("Pet")
        app.buttons["device-button"].tap()
        let exit = app.buttons["demo-exit-settings"]
        XCTAssertTrue(exit.appears(timeout: 10), "the Device sheet offers the way out instead of Unpair")
        XCTAssertFalse(app.buttons["unpair-button"].exists)
        attach("device-dark")
        exit.tap()
        XCTAssertTrue(app.buttons["scan-button"].appears(timeout: 10))
    }
}
