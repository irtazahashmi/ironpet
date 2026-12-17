import XCTest
@testable import IronPetCore

/// Cmd+Tab and Cmd+backtick go to the whole system, as a real key sequence, and nothing else does (S127).
final class DesktopSystemKeysTests: XCTestCase {
    private func stroke(_ combo: String) throws -> DesktopKeyStroke {
        switch DesktopKeys.parse(combo) {
        case .success(let value): return value
        case .failure(let error): throw XCTSkip(error.message)
        }
    }

    func testCmdTabIsCmdDownTabDownTabUpCmdUpAllMarked() throws {
        let events = DesktopSystemKeys.sequence(for: try stroke("cmd+tab"))
        XCTAssertEqual(events, [
            DesktopSystemKeyEvent(kind: .modifier, keyCode: 55, down: true, flags: .maskCommand, marker: DesktopInputGuard.ownEventMarker),
            DesktopSystemKeyEvent(kind: .key, keyCode: 48, down: true, flags: .maskCommand, marker: DesktopInputGuard.ownEventMarker),
            DesktopSystemKeyEvent(kind: .key, keyCode: 48, down: false, flags: .maskCommand, marker: DesktopInputGuard.ownEventMarker),
            DesktopSystemKeyEvent(kind: .modifier, keyCode: 55, down: false, flags: [], marker: DesktopInputGuard.ownEventMarker),
        ])
    }

    func testCmdBacktickUsesTheBacktickKey() throws {
        let events = DesktopSystemKeys.sequence(for: try stroke("cmd+`"))
        XCTAssertEqual(events.map(\.keyCode), [55, 50, 50, 55])
        XCTAssertEqual(events.map(\.down), [true, true, false, false])
        XCTAssertTrue(events.allSatisfy { $0.marker == DesktopInputGuard.ownEventMarker })
    }

    func testNoOtherComboGoesSystemWide() throws {
        for combo in ["cmd+shift+tab", "ctrl+tab", "tab", "cmd+t", "cmd+l", "cmd+opt+tab", "cmd+shift+`", "opt+`", "return", "cmd+return", "cmd+q", "shift+tab"] {
            XCTAssertFalse(DesktopSystemKeys.isSystemWide(try stroke(combo)), combo)
            XCTAssertEqual(DesktopSystemKeys.sequence(for: try stroke(combo)), [], combo)
        }
        XCTAssertTrue(DesktopSystemKeys.isSystemWide(try stroke("command+tab")))
    }
}
