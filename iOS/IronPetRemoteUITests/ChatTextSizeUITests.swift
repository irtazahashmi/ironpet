import IronPetKit
import UIKit
import Vision
import XCTest

/// The chat text size setting, and the composer scrolling to the end of a long draft, against the mock server.
class ChatTextSizeUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!
    var dark = false

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "Allow Paste") { alert in
            for label in ["Allow Paste", "Allow"] where alert.buttons[label].exists { alert.buttons[label].tap(); return true }
            return false
        }
    }

    override func tearDown() {
        UIPasteboard.general.items = []
        server.stop()
    }

    /// The chat the steps run on. A subclass sets `.phone`.
    var surface: ChatSurface { .mac }

    private var input: XCUIElement { app.textViews["chat-input"] }

    private func pair(reset: Bool = true) {
        if surface == .phone { app.launchPhoneSession(items: server.chat.items, extra: dark ? ["--force-dark"] : []); return }
        app.launchArguments = (reset ? ["--reset-credentials"] : []) + (dark ? ["--force-dark"] : [])
        app.launch()
        if reset {
            app.enterPairingLink(server.pairingLink)
            app.tapPairAndCloseSummary()
        }
    }

    private func openChat() {
        if surface == .phone { return }
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(input.appears(timeout: 20))
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func messageWidth() -> CGFloat {
        let text = app.staticTexts["Sizing message"]
        XCTAssertTrue(text.appears(timeout: 20))
        // Wait until two reads a fifth of a second apart agree, so a row that is still resizing is not measured.
        var height = text.frame.width
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.2)
            let next = text.frame.width
            if next == height { break }
            height = next
        }
        return height
    }

    private func chooseSize(_ label: String) {
        if surface == .phone { return }
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.appears(timeout: 20))
        more.tap()
        // The More tab keeps Settings open after the first visit.
        let settings = app.buttons["more-settings"]
        if !app.buttons["chat-text-size"].appears(timeout: 3) {
            XCTAssertTrue(settings.appears(timeout: 10))
            settings.tap()
        }
        let picker = app.buttons["chat-text-size"]
        XCTAssertTrue(picker.appears(timeout: 20))
        picker.tap()
        app.buttons[label].firstMatch.tap()
        XCTAssertTrue(app.buttons["chat-text-size"].appears(timeout: 10))
        XCTAssertTrue(app.buttons["chat-text-size"].label.hasSuffix(label), "picked \(label), shows \(app.buttons["chat-text-size"].label)")
    }

    private func seed() {
        server.chat.items = [RemoteChatItem(id: "u", kind: "user", date: Date(), text: "Sizing message"),
                             RemoteChatItem(id: "a", kind: "assistant", date: Date(), text: "An answer with `code` and a list.\n\n- one\n- two")]
    }

    // S1 and S2
    func testTheSizeSettingChangesTheMessagesAndSurvivesRelaunch() throws {
        // The size is an app-wide choice made in the Mac tabs' Settings, which a single phone session does not show.
        if surface == .phone { throw XCTSkip("the text size picker is in Settings, outside the session") }
        seed()
        // Long replies of wrapped paragraphs and lists between short messages, so the list has to scroll and measure rows on the way.
        server.chat.items = Self.longReplies() + server.chat.items
        pair()
        // Defaults outlive a test run on the simulator, so start from the default explicitly.
        chooseSize("Default")
        openChat()
        let standard = messageWidth()
        attach("chat-default")
        chooseSize("Small")
        openChat()
        let small = messageWidth()
        XCTAssertLessThan(small, standard, "the default is bigger than the old size")
        chooseSize("Extra large")
        openChat()
        let extra = messageWidth()
        attach("chat-extra-large")
        XCTAssertGreaterThan(extra, standard)
        app.terminate()
        pair(reset: false)
        openChat()
        XCTAssertEqual(messageWidth(), extra, accuracy: 0.5, "the choice survives a relaunch")
        // At the large size, scrolling the long replies leaves every block whole: no reply overlaps the next, and no reply or gap changes size.
        openChat()
        assertRepliesKeepTheirSizeWhileScrolling()
    }

    private static func longReplies() -> [RemoteChatItem] {
        let paragraph = "A paragraph of a reply that wraps onto several lines of the phone chat, with `code` in it."
        let list = "1. A numbered item that wraps onto three or four lines of the phone chat at the large text size, so its height depends on the width.\n2. A bullet-like second item that is long enough to wrap onto a second and a third line."
        return (1...14).flatMap { number -> [RemoteChatItem] in
            [RemoteChatItem(id: "ask-\(number)", kind: "user", date: Date(), text: "Question \(number)"),
             RemoteChatItem(id: "long-\(number)", kind: "assistant", date: Date(), text: [paragraph, list].joined(separator: "\n\n"))]
        }
    }

    /// The frames of the replies on screen by id. A reply that overlaps the next shows as one whose bottom is below the next one's top.
    private func replyFrames() -> [(id: String, frame: CGRect)] {
        let replies = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-long-' OR identifier BEGINSWITH 'bubble-ask-'"))
        // A reply the list has not built has an empty frame.
        // The frame of a row that is cut off at an edge is not where the row sits, so only rows that lie between the bars count.
        let window = app.windows.firstMatch.frame
        // The identifier and the frame come from one snapshot of the element. Read separately through the index, the list can scroll
        // between the two reads and give one reply the frame of its neighbour.
        return replies.allElementsBoundByIndex.compactMap { element -> (String, CGRect)? in
            guard let snapshot = try? element.snapshot() else { return nil }
            return (snapshot.identifier, snapshot.frame)
        }
            .filter { !$0.1.isEmpty && $0.1.minY > 130 && $0.1.maxY < window.height - 170 }.sorted { $0.1.minY < $1.1.minY }
    }

    private func assertRepliesKeepTheirSizeWhileScrolling() {
        let transcript = app.descendants(matching: .any)["transcript"].firstMatch
        XCTAssertTrue(transcript.appears(timeout: 20))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-long-'")).firstMatch.appears(timeout: 20), "a long reply is on screen")
        // Wait until two reads of the first reply a fifth of a second apart agree, so a list that is still opening is not measured.
        var last = replyFrames().map(\.frame)
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.2)
            let next = replyFrames().map(\.frame)
            if next == last { break }
            last = next
        }
        var heights: [String: CGFloat] = [:]
        var gaps: [String: CGFloat] = [:]
        var compared = 0
        // A bounded loop: each swipe moves the list up by most of a screen of replies.
        for step in 1...12 {
            for sample in 1...3 {
                let frames = replyFrames()
                for (id, frame) in frames {
                    if let known = heights[id] { XCTAssertEqual(frame.height, known, accuracy: 1, "\(id) changed height in step \(step), sample \(sample)") } else { heights[id] = frame.height }
                }
                for (a, b) in zip(frames, frames.dropFirst()) {
                    if a.frame.maxY > b.frame.minY + 0.5 { attach("overlap-step-\(step)-sample-\(sample)") }
                    XCTAssertLessThanOrEqual(a.frame.maxY, b.frame.minY + 0.5, "\(a.id) \(a.frame) overlaps \(b.id) \(b.frame) in step \(step), sample \(sample); rows on screen: \(frames.map { "\($0.id) \(Int($0.frame.minY))-\(Int($0.frame.maxY))" })")
                    let gap = b.frame.minY - a.frame.maxY
                    if let known = gaps["\(a.id)>\(b.id)"] { XCTAssertEqual(gap, known, accuracy: 1, "the gap from \(a.id) to \(b.id) changed in step \(step), sample \(sample)"); compared += 1 } else { gaps["\(a.id)>\(b.id)"] = gap }
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
            transcript.swipeDown()
        }
        XCTAssertGreaterThan(heights.count, 4, "the scroll passed several replies")
        XCTAssertGreaterThan(compared, 0, "a gap was seen again after it was first measured")
        attach("replies-after-scrolling")
    }

    // S3
    func testALongDraftScrollsToTheLastLineWhileTyping() {
        seed()
        pair()
        openChat()
        input.tap()
        for n in 1...30 { input.typeText("line \(n)\n") }
        input.typeText("the end")
        let value = input.value as? String ?? ""
        XCTAssertTrue(value.hasSuffix("the end"))
        XCTAssertTrue(input.isHittable)
        attach("long-draft-end")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists)
        // The caret line sits above the keyboard, so the field's frame ends above it.
        XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY + 1)
    }

    // S4, paste and rotation. Dictation needs a real device.
    func testAPastedLongTextCanBeScrolledToItsEndAfterRotation() {
        seed()
        pair()
        openChat()
        UIPasteboard.general.string = (1...60).map { "pasted line \($0)" }.joined(separator: "\n") + "\nfinal line"
        input.tap()
        input.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"]
        if paste.appears(timeout: 5) { paste.tap() }
        let pasted = NSPredicate { _, _ in (self.input.value as? String ?? "").hasSuffix("final line") }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: pasted, object: nil)], timeout: 10), .completed, "the pasted text is in the field")
        attach("pasted-end")
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = NSPredicate { _, _ in self.app.windows.firstMatch.frame.width > self.app.windows.firstMatch.frame.height }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: rotated, object: nil)], timeout: 10), .completed, "the app rotated")
        XCTAssertTrue(input.appears(timeout: 10))
        attach("pasted-end-landscape")
        input.swipeUp()
        XCTAssertTrue(input.isHittable)
        XCUIDevice.shared.orientation = .portrait
    }

    // Reported on a TestFlight build: five wrapped lines, with the keyboard up the fifth was cut off.
    func testFiveWrappedLinesAreAllVisibleWithTheKeyboardUpAndDown() {
        seed()
        // Enough rows that the transcript scrolls, so a drag on it can dismiss the keyboard.
        server.chat.items += (1...25).map { RemoteChatItem(id: "filler-\($0)", kind: "assistant", date: Date(), text: "Filler reply \($0)") }
        pair()
        openChat()
        input.tap()
        let emptyHeight = input.frame.height
        input.typeText("one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twenty-one twenty-two twenty-three twenty-four twenty-five twenty-six twenty-seven twenty-eight twenty-nine thirty thirty-one thirty-two thirty-three the end of text")
        attach("five-lines-keyboard-up")
        let send = app.buttons["send-button"]
        XCTAssertTrue(send.exists)
        let upHeight = input.frame.height
        XCTAssertGreaterThan(upHeight, emptyHeight, "the field grew with the wrapped lines")
        XCTAssertTrue((input.value as? String ?? "").hasSuffix("the end of text"))
        // The last wrapped line is drawn, not cut off by the field's edge.
        XCTAssertTrue(visibleText().localizedCaseInsensitiveContains("end of text"), "the last line is visible: \(visibleText())")
        // The text view ends before the send button, so no text runs under it.
        XCTAssertLessThanOrEqual(input.frame.maxX, send.frame.minX + 1)
        XCTAssertLessThanOrEqual(input.frame.maxY, app.keyboards.firstMatch.frame.minY + 1)
        // Dismiss the keyboard: the field keeps its height and the draft stays.
        // Dragging a scrollable transcript down dismisses the keyboard interactively and keeps the draft.
        // The list runs under the navigation bar, so its frame starts at the top of the window. The drag starts below the bar.
        app.descendants(matching: .any)["transcript"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(forDuration: 0.1, thenDragTo: app.keyboards.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertTrue(app.keyboards.firstMatch.vanishes(timeout: 5), "the keyboard went down")
        attach("five-lines-keyboard-down")
        XCTAssertEqual(input.frame.height, upHeight, accuracy: 1, "the field keeps its five-line height with the keyboard down")
        XCTAssertLessThanOrEqual(input.frame.maxX, send.frame.minX + 1)
    }

    /// The words the field shows right now, read from its pixels, so the test sees what the user sees.
    private func visibleText() -> String {
        guard let image = input.screenshot().image.cgImage else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    // Reported on a real iPhone: the line just past the field's maximum height broke but did not scroll into view.
    func testTheLineJustPastTheMaximumHeightScrollsIntoView() {
        seed()
        pair()
        openChat()
        input.tap()
        let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel"]
        for (index, word) in words.enumerated() {
            input.typeText(index == 0 ? word : "\n" + word)
            let shown = visibleText()
            XCTAssertTrue(shown.localizedCaseInsensitiveContains(word), "after line \(index + 1) the field shows \(word), but shows: \(shown)")
            if index == 4 {
                // Exactly five lines: all five show and the field does not need to scroll.
                XCTAssertEqual(input.value as? String, words[0...4].joined(separator: "\n"))
                // The first and the last line show, so the field did not scroll. The text reader can misread a word in the middle.
                for edge in [words[0], words[4]] { XCTAssertTrue(shown.localizedCaseInsensitiveContains(edge), "all five lines show, but shows: \(shown)") }
            }
            if index == 4 || index == 5 { attach("line-\(index + 1)") }
        }
    }
}
