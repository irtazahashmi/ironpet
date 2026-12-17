import XCTest
@testable import IronPetKit

final class WatchComplicationRouteTests: XCTestCase {
    func testVoiceURLParsesToStartListening() {
        XCTAssertEqual(WatchComplicationRoute.voiceURL.absoluteString, "ironpet-watch://voice")
        XCTAssertEqual(WatchComplicationRoute.action(for: WatchComplicationRoute.voiceURL), .startListening)
    }

    func testCaseInsensitiveSchemeAndHost() throws {
        let upper = try XCTUnwrap(URL(string: "IRONPET-WATCH://VOICE"))
        let mixed = try XCTUnwrap(URL(string: "IronPet-Watch://Voice/"))
        XCTAssertEqual(WatchComplicationRoute.action(for: upper), .startListening)
        XCTAssertEqual(WatchComplicationRoute.action(for: mixed), .startListening)
    }

    func testUnknownSchemeOrHostReturnsNil() throws {
        let urls = [
            "https://voice",
            "ironpet://voice",
            "ironpet-watch://settings",
            "ironpet-watch://",
            "ironpet-watch://voice/extra"
        ]
        for raw in urls {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(WatchComplicationRoute.action(for: url), "Expected nil for \(raw)")
        }
    }
}
