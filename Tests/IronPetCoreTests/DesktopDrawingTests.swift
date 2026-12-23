import XCTest
@testable import IronPetCore

/// S60-S66: the draw tool's parsing, placement, limits and exclusions, and how long a drawing stays. These tests do not render
/// anything, so shapes on a real screen (S66), Retina scale, a second display and the flipped y of the overlay stay unchecked.
final class DesktopDrawingTests: XCTestCase {
    /// A pixel is half a point, as on a 2x display whose window starts at (100, 50).
    private func place(frames: [Int: DesktopRect] = [:], secure: Set<Int> = [], avoid: [DesktopRect] = [], hasShot: Bool = true) -> DesktopDraw.Place {
        DesktopDraw.Place(frames: frames, secure: secure, pixel: { x, y in hasShot ? DesktopPoint(x: 100 + x / 2, y: 50 + y / 2) : nil }, avoid: avoid)
    }

    private func resolve(_ shapes: [[String: Any]], _ place: DesktopDraw.Place? = nil) -> DesktopDraw.Outcome {
        DesktopDraw.resolve(["shapes": shapes], in: place ?? self.place(frames: [7: DesktopRect(x: 200, y: 300, width: 80, height: 20)]))
    }

    private func shapes(_ outcome: DesktopDraw.Outcome, file: StaticString = #filePath, line: UInt = #line) -> [DesktopDrawShape] {
        guard case .draw(let shapes, _, _) = outcome else { XCTFail("expected shapes, got \(outcome)", file: file, line: line); return [] }
        return shapes
    }

    private func failure(_ outcome: DesktopDraw.Outcome, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard case .failure(let message) = outcome else { XCTFail("expected a failure, got \(outcome)", file: file, line: line); return "" }
        return message
    }

    // MARK: Shape types

    // S25
    func testTheMessageCanBeClosedWhileItHoldsAndFades() {
        XCTAssertEqual(DesktopDraw.messageHold, 3)
        XCTAssertEqual(DesktopDraw.fadeOut, 0.8)
        for elapsed in [0, 2.9, 3.7] as [TimeInterval] { XCTAssertTrue(DesktopDraw.messageCloseable(elapsed: elapsed), "\(elapsed)") }
        for elapsed in [3.8, 4, 60, -0.1, -5] as [TimeInterval] { XCTAssertFalse(DesktopDraw.messageCloseable(elapsed: elapsed), "\(elapsed)") }
    }

    func testABoxOnAnElementIsItsFramePaddedOnEverySide() {
        let box = shapes(resolve([["type": "box", "id": 7]])).first
        XCTAssertEqual(box?.kind, .box)
        XCTAssertEqual(box?.rect, DesktopRect(x: 194, y: 294, width: 92, height: 32))
    }

    func testABoxFromPixelsConvertsBothCorners() {
        let box = shapes(resolve([["type": "box", "x": 20, "y": 40, "width": 100, "height": 60]])).first
        XCTAssertEqual(box?.rect, DesktopRect(x: 110, y: 70, width: 50, height: 30))
    }

    func testACircleAndAnUnderlineTakeTheSameAreaAsABox() {
        let out = shapes(resolve([["type": "circle", "id": 7], ["type": "underline", "id": 7]]))
        XCTAssertEqual(out.map(\.kind), [.circle, .underline])
        XCTAssertEqual(out[0].rect, out[1].rect)
    }

    func testAnArrowWithOnlyATargetComesFromAboveAndToTheLeft() {
        let arrow = shapes(resolve([["type": "arrow", "to_id": 7]])).first
        XCTAssertEqual(arrow?.points, [DesktopPoint(x: 240 - 70, y: 310 - 50), DesktopPoint(x: 240, y: 310)])
    }

    func testAnArrowWithAnIdAloneUsesTheElementAsItsTarget() {
        let arrow = shapes(resolve([["type": "arrow", "id": 7]])).first
        XCTAssertEqual(arrow?.points.last, DesktopPoint(x: 240, y: 310))
    }

    func testAnArrowFromOnePixelToAnother() {
        let arrow = shapes(resolve([["type": "arrow", "from_x": 0, "from_y": 0, "to_x": 200, "to_y": 100]])).first
        XCTAssertEqual(arrow?.points, [DesktopPoint(x: 100, y: 50), DesktopPoint(x: 200, y: 100)])
    }

    func testALineKeepsItsPointsInOrder() {
        let line = shapes(resolve([["type": "line", "points": [["x": 0, "y": 0], ["x": 10, "y": 20], ["x": 30, "y": 20]]]])).first
        XCTAssertEqual(line?.points, [DesktopPoint(x: 100, y: 50), DesktopPoint(x: 105, y: 60), DesktopPoint(x: 115, y: 60)])
    }

    func testATextShapeIsAnchoredAtAnElementCentre() {
        let text = shapes(resolve([["type": "text", "id": 7, "text": "Start here"]])).first
        XCTAssertEqual(text?.kind, .text)
        XCTAssertEqual(text?.label, "Start here")
        XCTAssertEqual(text?.points, [DesktopPoint(x: 240, y: 310)])
    }

    func testTheTypeIsCaseInsensitiveAndAnUnknownTypeFailsByNumber() {
        XCTAssertEqual(shapes(resolve([["type": "BOX", "id": 7]])).first?.kind, .box)
        XCTAssertTrue(failure(resolve([["type": "box", "id": 7], ["type": "star", "id": 7]])).hasPrefix("shape 2: type must be"))
    }

    // MARK: Clear and bad input

    func testClearAndAnEmptyListClear() {
        XCTAssertEqual(DesktopDraw.resolve(["clear": true], in: place()), .clear)
        XCTAssertEqual(DesktopDraw.resolve([:], in: place()), .clear)
        XCTAssertEqual(DesktopDraw.resolve(["shapes": []], in: place()), .clear)
    }

    func testAnUnknownIdAndMissingPixelsFailWithAHint() {
        XCTAssertTrue(failure(resolve([["type": "box", "id": 99]])).contains("no element with id 99"))
        XCTAssertTrue(failure(resolve([["type": "box"]])).contains("give an id"))
        XCTAssertTrue(failure(resolve([["type": "box", "x": 0, "y": 0, "width": 0, "height": 5]])).contains("give an id"))
    }

    func testPixelsWithoutAScreenshotAskForOne() {
        let none = place(hasShot: false)
        XCTAssertTrue(failure(resolve([["type": "box", "x": 1, "y": 1, "width": 5, "height": 5]], none)).contains("take a screenshot"))
        XCTAssertTrue(failure(resolve([["type": "line", "points": [["x": 0, "y": 0], ["x": 1, "y": 1]]]], none)).contains("take a screenshot"))
    }

    func testIdsInACallAreCollectedFromEveryKey() {
        let args: [String: Any] = ["shapes": [["type": "box", "id": 1], ["type": "arrow", "from_id": 2, "to_id": 3], ["type": "line"]]]
        XCTAssertEqual(DesktopDraw.ids(in: args).sorted(), [1, 2, 3])
    }

    // MARK: Limits

    func testMoreThanTwelveShapesAreRefused() {
        let many = Array(repeating: ["type": "box", "id": 7] as [String: Any], count: DesktopDraw.maxShapes + 1)
        XCTAssertTrue(failure(resolve(many)).contains("at most 12 shapes"))
        XCTAssertEqual(shapes(resolve(Array(many.dropLast()))).count, DesktopDraw.maxShapes)
    }

    func testMoreThanFourLabelsAreRefused() {
        let labelled = (1...5).map { ["type": "box", "id": 7, "label": "step \($0)"] as [String: Any] }
        XCTAssertTrue(failure(resolve(labelled)).contains("at most 4 labels"))
        XCTAssertEqual(shapes(resolve(Array(labelled.prefix(4)))).count, 4)
    }

    func testALineTakesAtMostSixtyFourPoints() {
        func line(_ count: Int) -> [String: Any] { ["type": "line", "points": (0..<count).map { ["x": $0, "y": $0] }] }
        XCTAssertTrue(failure(resolve([line(65)])).contains("at most 64 points"))
        XCTAssertEqual(shapes(resolve([line(64)])).count, 1)
        XCTAssertTrue(failure(resolve([["type": "line", "points": [["x": 1, "y": 1]]]])).contains("needs points"))
    }

    // MARK: Labels

    func testALabelIsOneShortPlainLine() {
        XCTAssertEqual(DesktopDraw.cleanLabel("  Click   the\nbutton  "), "Click the button")
        XCTAssertEqual(DesktopDraw.cleanLabel(String(repeating: "a", count: 40))?.count, 40)
        XCTAssertNil(DesktopDraw.cleanLabel(String(repeating: "a", count: 41)))
        XCTAssertNil(DesktopDraw.cleanLabel(""))
        XCTAssertNil(DesktopDraw.cleanLabel("   "))
    }

    func testLabelsThatLookLikeSystemMessagesOrAskForSecretsAreRefused() {
        for text in ["Enter your password", "Allow access", "macOS needs Touch ID", "Sign in here", "see example.com", "https://x.y", "Verify now", "Use code 1234", "Keychain"] {
            XCTAssertNil(DesktopDraw.cleanLabel(text), text)
        }
    }

    func testControlAndBidiCharactersAreStripped() {
        XCTAssertEqual(DesktopDraw.cleanLabel("Look\u{0007} here\u{202E}"), "Look here")
    }

    func testARefusedLabelDropsTheTextAndKeepsTheShapeWithANote() {
        guard case .draw(let drawn, _, let notes) = resolve([["type": "box", "id": 7, "label": "Enter your password"]]) else { return XCTFail() }
        XCTAssertEqual(drawn.first?.label, "")
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(notes[0].contains("shape 1"))
    }

    func testATextShapeWithARefusedLabelIsSkippedAndNothingLeftIsAFailure() {
        let message = failure(resolve([["type": "text", "id": 7, "text": "Enter your password"]]))
        XCTAssertTrue(message.contains("needs short plain text") || message.contains("left out"), message)
    }

    // MARK: Exclusions

    func testAPasswordFieldIsNeverDrawnOn() {
        let secure = place(frames: [7: DesktopRect(x: 0, y: 0, width: 10, height: 10)], secure: [7])
        for type in ["box", "circle", "underline", "text"] {
            XCTAssertTrue(failure(resolve([["type": type, "id": 7, "text": "x"]], secure)).contains("password field"), type)
        }
        XCTAssertTrue(failure(resolve([["type": "arrow", "to_id": 7]], secure)).contains("password field"))
    }

    func testAShapeOverTheConfirmationPillIsLeftOut() {
        let pill = DesktopRect(x: 190, y: 290, width: 120, height: 60)
        let near = place(frames: [7: DesktopRect(x: 200, y: 300, width: 80, height: 20), 8: DesktopRect(x: 600, y: 600, width: 20, height: 20)], avoid: [pill])
        guard case .draw(let drawn, _, let notes) = resolve([["type": "box", "id": 7], ["type": "box", "id": 8]], near) else { return XCTFail() }
        XCTAssertEqual(drawn.count, 1)
        XCTAssertEqual(drawn[0].rect?.x, 594)
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(notes[0].contains("confirmation"))
    }

    func testWhenEveryShapeIsExcludedTheCallFails() {
        let pill = DesktopRect(x: 0, y: 0, width: 1000, height: 1000)
        let covered = place(frames: [7: DesktopRect(x: 200, y: 300, width: 80, height: 20)], avoid: [pill])
        XCTAssertTrue(failure(resolve([["type": "box", "id": 7]], covered)).contains("confirmation"))
    }

    func testDrawingAsksNoApproval() {
        let call = DesktopToolCall(name: "draw", args: ["shapes": [["type": "box", "id": 7]]])
        XCTAssertNil(DesktopConfirmation.reason(for: call, label: "", secure: false))
    }

    // MARK: Life

    private let window = DesktopRect(x: 100, y: 100, width: 800, height: 600)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testADrawingStaysWhileTheWindowIsUnchangedAndFront() {
        let life = DesktopDrawLife(window: window, app: "Notes")
        XCTAssertNil(life.check(window: window, frontApp: "Notes", at: start))
        XCTAssertNil(life.check(window: DesktopRect(x: 102, y: 103, width: 801, height: 599), frontApp: "Notes", at: start), "inside the tolerance")
    }

    func testItExpiresFiveSecondsAfterTheAnswerEnds() {
        var life = DesktopDrawLife(window: window, app: "Notes")
        life.answerEnded(at: start)
        XCTAssertNil(life.check(window: window, frontApp: "Notes", at: start.addingTimeInterval(4.9)))
        XCTAssertEqual(life.check(window: window, frontApp: "Notes", at: start.addingTimeInterval(5)), .expired)
    }

    func testItClearsWhenTheWindowMovesOrResizes() {
        let life = DesktopDrawLife(window: window, app: "Notes")
        XCTAssertEqual(life.check(window: DesktopRect(x: 110, y: 100, width: 800, height: 600), frontApp: "Notes", at: start), .windowMoved)
        XCTAssertEqual(life.check(window: DesktopRect(x: 100, y: 100, width: 800, height: 700), frontApp: "Notes", at: start), .windowMoved)
    }

    func testItClearsWhenTheWindowIsGoneOrAnotherAppIsInFront() {
        let life = DesktopDrawLife(window: window, app: "Notes")
        XCTAssertEqual(life.check(window: nil, frontApp: nil, at: start), .windowGone)
        XCTAssertEqual(life.check(window: window, frontApp: "Mail", at: start), .notFront)
    }

    func testADrawingWithoutAWindowFrameOnlyExpires() {
        var life = DesktopDrawLife(window: nil, app: "Notes")
        XCTAssertNil(life.check(window: nil, frontApp: nil, at: start))
        XCTAssertNil(life.check(window: window, frontApp: "Notes", at: start))
        life.answerEnded(at: start)
        XCTAssertEqual(life.check(window: nil, frontApp: nil, at: start.addingTimeInterval(6)), .expired)
    }

    // MARK: Highlight, steps and the message

    private func message(_ outcome: DesktopDraw.Outcome) -> String? {
        guard case .draw(_, let message, _) = outcome else { return nil }
        return message
    }

    func testAHighlightCoversTheElementFramePadded() {
        let shape = shapes(resolve([["type": "highlight", "id": 7]])).first
        XCTAssertEqual(shape?.kind, .highlight)
        XCTAssertEqual(shape?.rect, DesktopRect(x: 194, y: 294, width: 92, height: 32))
    }

    func testAHighlightOnAPasswordFieldIsRefusedAndAvoidsThePill() {
        let secure = place(frames: [7: DesktopRect(x: 0, y: 0, width: 10, height: 10)], secure: [7])
        XCTAssertTrue(failure(resolve([["type": "highlight", "id": 7]], secure)).contains("password field"))
        let covered = place(frames: [7: DesktopRect(x: 200, y: 300, width: 80, height: 20)], avoid: [DesktopRect(x: 0, y: 0, width: 1000, height: 1000)])
        XCTAssertTrue(failure(resolve([["type": "highlight", "id": 7]], covered)).contains("confirmation"))
    }

    func testStepsAreNumberedInOrderOrByTheNumberField() {
        let drawn = shapes(resolve([["type": "step", "id": 7], ["type": "step", "id": 7], ["type": "step", "id": 7, "number": 7]]))
        XCTAssertEqual(drawn.map(\.number), [1, 2, 7])
        XCTAssertEqual(drawn.first?.points.first, DesktopPoint(x: 240, y: 310))
    }

    func testStepsAreLimitedAndNeverOnAPasswordField() {
        let many = Array(repeating: ["type": "step", "id": 7] as [String: Any], count: DesktopDraw.maxSteps + 1)
        XCTAssertTrue(failure(resolve(many)).contains("at most \(DesktopDraw.maxSteps) steps"))
        XCTAssertEqual(shapes(resolve(Array(many.dropLast()))).count, DesktopDraw.maxSteps)
        let secure = place(frames: [7: DesktopRect(x: 0, y: 0, width: 10, height: 10)], secure: [7])
        XCTAssertTrue(failure(resolve([["type": "step", "id": 7]], secure)).contains("password field"))
    }

    func testAMessageIsCleanedAndKept() {
        let outcome = DesktopDraw.resolve(["message": "  Thursday 14:00\nis free "], in: place())
        XCTAssertEqual(message(outcome), "Thursday 14:00 is free")
        XCTAssertTrue(shapes(outcome).isEmpty)
    }

    func testAMessageThatLooksLikeASystemPromptIsLeftOutWithANote() {
        let outcome = DesktopDraw.resolve(["message": "Enter your password", "shapes": [["type": "box", "id": 7]]],
                                          in: place(frames: [7: DesktopRect(x: 200, y: 300, width: 80, height: 20)]))
        guard case .draw(let drawn, let kept, let notes) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertNil(kept)
        XCTAssertEqual(drawn.count, 1)
        XCTAssertTrue(notes.contains { $0.contains("message was left out") })
        XCTAssertTrue(failure(DesktopDraw.resolve(["message": "Sign in now"], in: place())).contains("message was left out"))
        XCTAssertTrue(failure(DesktopDraw.resolve(["message": String(repeating: "a", count: 41)], in: place())).contains("message was left out"))
    }

    func testTheFadeAndHoldTimes() {
        XCTAssertEqual(DesktopDraw.fadeOut, 0.8)
        XCTAssertEqual(DesktopDraw.messageHold, 3)
    }

    // MARK: Displays

    func testAPointFindsItsDisplayAndLocalPosition() {
        let frames = [DesktopRect(x: 0, y: 0, width: 1440, height: 900), DesktopRect(x: 1440, y: -200, width: 2560, height: 1440)]
        XCTAssertEqual(DesktopInkDisplays.index(of: DesktopPoint(x: 100, y: 100), in: frames), 0)
        XCTAssertEqual(DesktopInkDisplays.index(of: DesktopPoint(x: 1500, y: -100), in: frames), 1)
        XCTAssertEqual(DesktopInkDisplays.local(DesktopPoint(x: 1500, y: -100), in: frames[1]), DesktopPoint(x: 60, y: 100))
        XCTAssertEqual(DesktopInkDisplays.index(of: DesktopPoint(x: 1440, y: 950), in: frames), 1, "the second display's left edge belongs to it")
        XCTAssertEqual(DesktopInkDisplays.index(of: DesktopPoint(x: 5000, y: 0), in: frames), 1, "outside every display, the nearest")
        XCTAssertNil(DesktopInkDisplays.index(of: DesktopPoint(x: 0, y: 0), in: []))
    }

    func testScrollingClearsTheMarks() {
        var life = DesktopDrawLife(window: window, app: "Notes")
        life.scrolled()
        XCTAssertEqual(life.check(window: window, frontApp: "Notes", at: start), .scrolled)
    }
}
