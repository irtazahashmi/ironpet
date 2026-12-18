import XCTest
@testable import IronPetCore

final class DesktopSystemKeyActionTests: XCTestCase {
    private let marker = DesktopInputGuard.ownEventMarker

    // S30
    func testTheNamesParseWhateverTheCaseOrSeparator() {
        for (raw, action) in [("volume_down", DesktopSystemKeyAction.volumeDown), ("Volume Down", .volumeDown), ("volume-down", .volumeDown), (" MUTE ", .mute)] {
            XCTAssertEqual(try? DesktopSystemKeyAction.parse(raw).get(), action, raw)
        }
    }

    func testAnythingElseFailsAndListsTheElevenNames() {
        for raw in ["f11", "cmd+q", "cmd+tab", "volume", ""] {
            guard case .failure(let error) = DesktopSystemKeyAction.parse(raw) else { return XCTFail("\(raw) parsed") }
            XCTAssertEqual(DesktopSystemKeyAction.allCases.count, 11)
            for name in DesktopSystemKeyAction.names { XCTAssertTrue(error.message.contains(name), error.message) }
            XCTAssertTrue(error.message.hasSuffix("For a key in one app use key."), error.message)
        }
    }

    // S31
    func testVolumeDownFiveTimesIsTenAlternatingMediaEvents() {
        let events = DesktopSystemKeyAction.volumeDown.events(count: 5)
        XCTAssertEqual(events.count, 10)
        XCTAssertEqual(events.map(\.down), (0..<10).map { $0 % 2 == 0 })
        XCTAssertTrue(events.allSatisfy { $0.kind == .media && $0.keyCode == 1 && $0.marker == marker && $0.flags == [] })
    }

    func testTheCountIsClampedToOneThroughSixteen() {
        XCTAssertEqual(DesktopSystemKeyAction.volumeDown.events(count: 0).count, 2)
        XCTAssertEqual(DesktopSystemKeyAction.volumeDown.events(count: -3).count, 2)
        XCTAssertEqual(DesktopSystemKeyAction.volumeDown.events(count: nil).count, 2)
        XCTAssertEqual(DesktopSystemKeyAction.volumeUp.events(count: 40).count, 32)
        XCTAssertEqual(DesktopSystemKeyAction.brightnessUp.events(count: 16).count, 32)
    }

    func testEachMediaKeyHasItsNXCodeAndThoseThatDoNotRepeatPressOnce() {
        let codes: [(DesktopSystemKeyAction, UInt16)] = [(.mute, 7), (.volumeUp, 0), (.brightnessUp, 2), (.brightnessDown, 3), (.playPause, 16), (.nextTrack, 17), (.previousTrack, 18)]
        for (action, code) in codes { XCTAssertEqual(action.events(count: 1).map(\.keyCode), [code, code], "\(action)") }
        for action in [DesktopSystemKeyAction.playPause, .mute, .nextTrack, .previousTrack] { XCTAssertEqual(action.events(count: 9).count, 2, "\(action)") }
        for action in [DesktopSystemKeyAction.appSwitcher, .spotlight, .missionControl] { XCTAssertEqual(action.events(count: 9).count, action == .missionControl ? 2 : 4, "\(action)") }
    }

    func testTheThreeShortcuts() {
        let tab = DesktopKeyStroke(keyCode: 48, flags: .maskCommand, label: "cmd+tab")
        XCTAssertEqual(DesktopSystemKeyAction.appSwitcher.events(count: nil), DesktopSystemKeys.sequence(for: tab))
        XCTAssertEqual(DesktopSystemKeyAction.spotlight.events(count: nil), [
            DesktopSystemKeyEvent(kind: .modifier, keyCode: 55, down: true, flags: .maskCommand),
            DesktopSystemKeyEvent(kind: .key, keyCode: 49, down: true, flags: .maskCommand),
            DesktopSystemKeyEvent(kind: .key, keyCode: 49, down: false, flags: .maskCommand),
            DesktopSystemKeyEvent(kind: .modifier, keyCode: 55, down: false, flags: []),
        ])
        XCTAssertEqual(DesktopSystemKeyAction.missionControl.events(count: nil), [
            DesktopSystemKeyEvent(kind: .key, keyCode: 160, down: true, flags: []),
            DesktopSystemKeyEvent(kind: .key, keyCode: 160, down: false, flags: []),
        ])
    }

    func testTheMediaDataAndFlags() {
        XCTAssertEqual(DesktopSystemKeys.mediaData1(code: 1, down: true), 0x10A00)
        XCTAssertEqual(DesktopSystemKeys.mediaData1(code: 1, down: false), 0x10B00)
        XCTAssertEqual(DesktopSystemKeys.mediaFlags(down: true), 0xA00)
        XCTAssertEqual(DesktopSystemKeys.mediaFlags(down: false), 0xB00)
    }

    func testTheDoneTextsOfTheActionsThatReadNothingBack() {
        XCTAssertEqual(DesktopSystemKeyAction.brightnessDown.doneText(presses: 3), "Pressed brightness down 3 times. ironpet cannot read the brightness back.")
        XCTAssertEqual(DesktopSystemKeyAction.playPause.doneText(presses: 1), "Sent play or pause to the Mac's media controls.")
        for action in [DesktopSystemKeyAction.spotlight, .missionControl, .appSwitcher] {
            XCTAssertTrue(action.doneText(presses: 1).hasSuffix(DesktopSystemKeys.afterNote), "\(action)")
        }
    }
}
