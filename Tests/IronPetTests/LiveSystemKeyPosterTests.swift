import AppKit
import IronPetMacServer
import XCTest
import IronPetCore
@testable import IronPet

/// S36: the media event is built, never posted, so it runs on CI.
final class LiveKeyPosterTests: XCTestCase {
    func testAVolumeDownEventIsASystemDefinedEventOfSubtypeEightWithTheMarker() throws {
        let event = DesktopKeyEvent(kind: .media, keyCode: 1, down: true, flags: [])
        let cg = try XCTUnwrap(LiveKeyPoster.cgEvent(for: event, source: nil))
        XCTAssertEqual(cg.type.rawValue, 14, "NX_SYSDEFINED")
        let ns = try XCTUnwrap(NSEvent(cgEvent: cg))
        XCTAssertEqual(ns.subtype.rawValue, 8)
        XCTAssertEqual(ns.data1, 0x10A00)
        XCTAssertEqual(cg.getIntegerValueField(.eventSourceUserData), DesktopInputGuard.ownEventMarker)
    }

    func testTheUpEventHasTheUpState() throws {
        let cg = try XCTUnwrap(LiveKeyPoster.cgEvent(for: DesktopKeyEvent(kind: .media, keyCode: 1, down: false, flags: []), source: nil))
        XCTAssertEqual(NSEvent(cgEvent: cg)?.data1, 0x10B00)
    }

    /// S110: key, typed, pointer and scroll events are built here and never posted. Each carries the own-event marker.
    func testKeyTypedPointerAndScrollEventsCarryTheMarker() throws {
        let source = CGEventSource(stateID: .combinedSessionState)
        let stroke = DesktopKeyStroke(keyCode: 17, flags: [.maskCommand, .maskShift], label: "cmd+shift+t")
        for event in DesktopKeySequence.events(for: stroke) {
            let cg = try XCTUnwrap(LiveKeyPoster.cgEvent(for: event, source: source))
            XCTAssertEqual(cg.getIntegerValueField(.eventSourceUserData), DesktopInputGuard.ownEventMarker)
            XCTAssertEqual(cg.flags.rawValue & 0x00FF_0000, UInt64(event.flags.rawValue) & 0x00FF_0000)
        }
        for cg in try XCTUnwrap(LiveKeyPoster.typedEvents("héllo 😀", source: source)) {
            XCTAssertEqual(cg.getIntegerValueField(.eventSourceUserData), DesktopInputGuard.ownEventMarker)
        }
        let point = DesktopPoint(x: 10, y: 20)
        for event in DesktopMouse.events(button: .right, count: 2, flags: [], at: point) + DesktopMouse.dragPlan(from: point, to: DesktopPoint(x: 50, y: 60)).map(\.event) {
            let cg = try XCTUnwrap(LiveSystemPointer.cgEvent(for: event, source: source))
            XCTAssertEqual(cg.getIntegerValueField(.eventSourceUserData), DesktopInputGuard.ownEventMarker)
        }
        let scroll = try XCTUnwrap(LiveSystemPointer.cgEvent(for: DesktopScrollEvent(direction: .down, amount: 3, unit: .line, at: point), source: source))
        XCTAssertEqual(scroll.getIntegerValueField(.eventSourceUserData), DesktopInputGuard.ownEventMarker)
        XCTAssertEqual(scroll.getIntegerValueField(.scrollWheelEventDeltaAxis1), -3)
    }

    /// S117: while the helper's own pointer sequence runs, the avatar's hover area does not react, so the panel stays click-through.
    @MainActor
    func testThePointerAreaWaitsOutAnOwnPointerSequence() async {
        var changes: [Bool] = []
        var busy = true
        let area = DesktopPointerArea(area: { CGRect(x: 0, y: 0, width: 100, height: 100) }, location: { CGPoint(x: 50, y: 50) },
                                      busy: { _ in busy }, onChange: { changes.append($0) })
        area.start()
        XCTAssertEqual(changes, [], "busy: the pointer entering is not taken")
        busy = false
        area.update()
        XCTAssertEqual(changes, [true], "once the sequence has ended, a pointer still inside counts")
        area.stop()
    }
}
