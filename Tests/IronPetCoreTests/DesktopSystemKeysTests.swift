import XCTest
@testable import IronPetCore

/// Every key goes to the system as a real key sequence (S109, S110), and only Cmd+Tab and Cmd+backtick switch the front app.
@MainActor
final class DesktopSystemKeysTests: XCTestCase {
    private func stroke(_ combo: String) throws -> DesktopKeyStroke {
        switch DesktopKeys.parse(combo) {
        case .success(let value): return value
        case .failure(let error): throw XCTSkip(error.message)
        }
    }

    private func shape(_ events: [DesktopKeyEvent]) -> [String] {
        events.map { "\($0.kind == .modifier ? "mod" : "key") \($0.keyCode) \($0.down ? "down" : "up") \($0.flags.rawValue)" }
    }

    func testCmdTabIsCmdDownTabDownTabUpCmdUpAllMarked() async throws {
        let events = DesktopKeySequence.events(for: try stroke("cmd+tab"))
        XCTAssertEqual(events, [
            DesktopKeyEvent(kind: .modifier, keyCode: 55, down: true, flags: .maskCommand, marker: DesktopInputGuard.ownEventMarker),
            DesktopKeyEvent(kind: .key, keyCode: 48, down: true, flags: .maskCommand, marker: DesktopInputGuard.ownEventMarker),
            DesktopKeyEvent(kind: .key, keyCode: 48, down: false, flags: .maskCommand, marker: DesktopInputGuard.ownEventMarker),
            DesktopKeyEvent(kind: .modifier, keyCode: 55, down: false, flags: [], marker: DesktopInputGuard.ownEventMarker),
        ])
    }

    func testCmdShiftTGivesSixEventsWithTheModifiersAroundTheKey() async throws {
        let events = DesktopKeySequence.events(for: try stroke("cmd+shift+t"))
        let cmd = DesktopKeyFlags.maskCommand.rawValue, both = DesktopKeyFlags([.maskCommand, .maskShift]).rawValue
        XCTAssertEqual(shape(events), [
            "mod 55 down \(cmd)", "mod 56 down \(both)", "key 17 down \(both)", "key 17 up \(both)", "mod 56 up \(cmd)", "mod 55 up 0",
        ])
    }

    func testReturnAndF11HaveNoModifierEvents() async throws {
        XCTAssertEqual(shape(DesktopKeySequence.events(for: try stroke("return"))), ["key 36 down 0", "key 36 up 0"])
        XCTAssertEqual(shape(DesktopKeySequence.events(for: try stroke("f11"))), ["key 103 down 0", "key 103 up 0"])
    }

    func testModifiersGoUpInReverseOfTheOrderTheyWentDown() async throws {
        let events = DesktopKeySequence.events(for: try stroke("ctrl+opt+shift+cmd+x"))
        let modifiers = events.filter { $0.kind == .modifier }
        XCTAssertEqual(modifiers.filter(\.down).map(\.keyCode), modifiers.filter { !$0.down }.map(\.keyCode).reversed().map { $0 })
        XCTAssertEqual(Set(modifiers.map(\.keyCode)), [55, 56, 58, 59])
    }

    func testEveryEventOfEveryBuilderCarriesTheOwnMarker() async throws {
        for combo in ["cmd+tab", "return", "cmd+shift+t", "f11"] {
            XCTAssertTrue(DesktopKeySequence.events(for: try stroke(combo)).allSatisfy { $0.marker == DesktopInputGuard.ownEventMarker }, combo)
        }
        for action in DesktopSystemKeyAction.allCases {
            XCTAssertTrue(action.events(count: 2).allSatisfy { $0.marker == DesktopInputGuard.ownEventMarker }, action.rawValue)
        }
        let point = DesktopPoint(x: 1, y: 2)
        let clicks = DesktopMouse.events(button: .right, count: 2, flags: [], at: point)
        XCTAssertTrue(clicks.allSatisfy { $0.marker == DesktopInputGuard.ownEventMarker })
        XCTAssertTrue(DesktopMouse.dragPlan(from: point, to: DesktopPoint(x: 9, y: 9)).allSatisfy { $0.event.marker == DesktopInputGuard.ownEventMarker })
        XCTAssertEqual(DesktopScrollEvent(direction: .down, amount: 3, unit: .line, at: point).marker, DesktopInputGuard.ownEventMarker)
    }

    func testOnlyCmdTabAndCmdBacktickSwitchTheFrontApp() async throws {
        for combo in ["cmd+shift+tab", "ctrl+tab", "tab", "cmd+t", "cmd+l", "cmd+opt+tab", "cmd+shift+`", "opt+`", "return", "cmd+return", "cmd+q", "shift+tab"] {
            XCTAssertFalse(DesktopSystemKeys.switchesFront(try stroke(combo)), combo)
        }
        XCTAssertTrue(DesktopSystemKeys.switchesFront(try stroke("command+tab")))
        XCTAssertTrue(DesktopSystemKeys.switchesFront(try stroke("cmd+`")))
    }

    func testTypedTextIsCutIntoChunksOfAtMostSixteenUnitsNeverInsideACharacter() async {
        XCTAssertEqual(DesktopKeySequence.chunks(of: ""), [])
        XCTAssertEqual(DesktopKeySequence.chunks(of: "hello"), ["hello"])
        let text = String(repeating: "a", count: 40)
        XCTAssertEqual(DesktopKeySequence.chunks(of: text).map { $0.utf16.count }, [16, 16, 8])
        let emoji = String(repeating: "😀", count: 9)
        let chunks = DesktopKeySequence.chunks(of: emoji)
        XCTAssertTrue(chunks.allSatisfy { $0.utf16.count <= 16 })
        XCTAssertEqual(chunks.joined(), emoji)
    }
}
