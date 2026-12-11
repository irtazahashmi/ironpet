import XCTest
@testable import IronPetKit

final class DashboardWebTests: XCTestCase {
    func testHeightIsMeasuredCappedAtSixHundredAndOverriddenByAnExplicitHeight() {
        XCTAssertEqual(DashboardWeb.height(measured: nil, explicit: nil), 0)
        XCTAssertEqual(DashboardWeb.height(measured: 120.2, explicit: nil), 121)
        XCTAssertEqual(DashboardWeb.height(measured: 600, explicit: nil), 600)
        XCTAssertEqual(DashboardWeb.height(measured: 2400, explicit: nil), 600)
        XCTAssertEqual(DashboardWeb.height(measured: 2400, explicit: 900), 900)
        XCTAssertEqual(DashboardWeb.height(measured: 50, explicit: 200), 200)
        XCTAssertEqual(DashboardWeb.height(measured: 50, explicit: 0), 50, "a zero height is not an override")
        XCTAssertEqual(DashboardWeb.height(measured: 50, explicit: -5), 50)
        XCTAssertEqual(DashboardWeb.height(measured: 50, explicit: .nan), 50)
    }

    func testThePageScrollsOnlyWhenTheContentIsTallerThanTheCard() {
        XCTAssertFalse(DashboardWeb.scrolls(measured: nil, cardHeight: 0))
        XCTAssertFalse(DashboardWeb.scrolls(measured: 300, cardHeight: 300))
        XCTAssertTrue(DashboardWeb.scrolls(measured: 2400, cardHeight: 600))
    }

    func testTheDocumentCarriesThePolicyBeforeTheHTML() throws {
        let doc = DashboardWeb.document(html: "<h1>Hi</h1>", dark: false, fontSize: 13)
        XCTAssertTrue(doc.contains("<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:\">"))
        let policy = try XCTUnwrap(doc.range(of: "Content-Security-Policy"))
        let body = try XCTUnwrap(doc.range(of: "<h1>Hi</h1>"))
        XCTAssertLessThan(policy.lowerBound, body.lowerBound)
    }

    func testTheDocumentSetsColourSchemeAndTextSize() {
        let light = DashboardWeb.document(html: "x", dark: false, fontSize: 13)
        XCTAssertTrue(light.contains("color-scheme: light"))
        XCTAssertFalse(light.contains("color-scheme: dark"))
        XCTAssertTrue(light.contains("--ironpet-font-size: 13px"))
        let dark = DashboardWeb.document(html: "x", dark: true, fontSize: DashboardWeb.fontSize(scale: 1.25))
        XCTAssertTrue(dark.contains("color-scheme: dark"))
        XCTAssertTrue(dark.contains("<meta name=\"color-scheme\" content=\"dark\">"))
        XCTAssertTrue(dark.contains("font-size: 16.25px"))
        XCTAssertTrue(dark.contains("--ironpet-font-size: 16.25px"))
    }

    func testOnlyADifferentDocumentReloads() {
        let a = DashboardWeb.document(html: "a", dark: false, fontSize: 13)
        XCTAssertTrue(DashboardWeb.shouldReload(current: nil, new: a))
        XCTAssertFalse(DashboardWeb.shouldReload(current: a, new: DashboardWeb.document(html: "a", dark: false, fontSize: 13)))
        XCTAssertTrue(DashboardWeb.shouldReload(current: a, new: DashboardWeb.document(html: "b", dark: false, fontSize: 13)))
        XCTAssertTrue(DashboardWeb.shouldReload(current: a, new: DashboardWeb.document(html: "a", dark: true, fontSize: 13)))
    }

    func testAClickedLinkOpensInTheBrowserAndTheWebViewStaysPut() throws {
        let site = try XCTUnwrap(URL(string: "https://ironpet.ai/docs"))
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: true, url: site), .openExternally(site))
        let mail = try XCTUnwrap(URL(string: "mailto:a@b.co"))
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: true, url: mail), .openExternally(mail))
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: true, url: URL(string: "file:///etc/passwd")), .cancel)
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: true, url: URL(string: "javascript:alert(1)")), .cancel)
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: true, url: nil), .cancel)
    }

    func testOnlyTheDocumentTheAppLoadsItselfIsAllowed() throws {
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: false, url: URL(string: "about:blank")), .allow)
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: false, url: nil), .allow)
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: false, url: URL(string: "https://example.com/x.png")), .cancel)
        XCTAssertEqual(DashboardWeb.navigation(isLinkActivated: false, url: URL(string: "about:blank"), isMainFrame: false), .cancel)
    }

    func testAWebNodeSurvivesTheWire() throws {
        let node = DashboardNode(type: "web", grow: true, html: "<b>x</b>", height: 240)
        let back = try JSONDecoder().decode(DashboardNode.self, from: JSONEncoder().encode(node))
        XCTAssertEqual(back, node)
    }
}
