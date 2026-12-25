import XCTest
@testable import IronPet
@testable import IronPetCore

/// S6: the Connect apps screen lists apps with no network, and an icon that is not bundled falls back to a placeholder letter.
final class ConnectAppsIconTests: XCTestCase {
    func testAnUnknownSlugHasNoIconAndGetsAPlaceholderLetter() {
        XCTAssertNil(AppIcon.image("no-such-app"))
        XCTAssertNil(AppIcon.image("basecamp"), "a search result with no bundled icon")
        XCTAssertEqual(AppIcon.initial("Basecamp"), "B")
        XCTAssertEqual(AppIcon.initial("_1password"), "1", "the leading underscore is skipped")
        XCTAssertEqual(AppIcon.initial(""), "")
    }

    func testEveryPickedAppHasABundledIconThatLoads() {
        for entry in ComposioCatalog.shared.picked { XCTAssertNotNil(AppIcon.image(entry.slug), entry.slug) }
    }

    func testTheScreenListsEveryPickedAppWithoutAnyNetworkAccess() {
        let model = ConnectAppsModel(signedIn: false, apps: [])
        XCTAssertEqual(model.sections.flatMap(\.tiles).map(\.slug), ComposioCatalog.shared.picked.map(\.slug))
    }
}
