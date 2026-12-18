import AppKit
import XCTest
import IronPetCore
@testable import IronPet

/// S36: the media event is built, never posted, so it runs on CI.
final class LiveSystemKeyPosterTests: XCTestCase {
    func testAVolumeDownEventIsASystemDefinedEventOfSubtypeEightWithTheMarker() throws {
        let event = DesktopSystemKeyEvent(kind: .media, keyCode: 1, down: true, flags: [])
        let cg = try XCTUnwrap(LiveSystemKeyPoster.cgEvent(for: event, source: nil))
        XCTAssertEqual(cg.type.rawValue, 14, "NX_SYSDEFINED")
        let ns = try XCTUnwrap(NSEvent(cgEvent: cg))
        XCTAssertEqual(ns.subtype.rawValue, 8)
        XCTAssertEqual(ns.data1, 0x10A00)
        XCTAssertEqual(cg.getIntegerValueField(.eventSourceUserData), DesktopInputGuard.ownEventMarker)
    }

    func testTheUpEventHasTheUpState() throws {
        let cg = try XCTUnwrap(LiveSystemKeyPoster.cgEvent(for: DesktopSystemKeyEvent(kind: .media, keyCode: 1, down: false, flags: []), source: nil))
        XCTAssertEqual(NSEvent(cgEvent: cg)?.data1, 0x10B00)
    }
}
