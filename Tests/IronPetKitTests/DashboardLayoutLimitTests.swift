import XCTest
@testable import IronPetKit

final class DashboardLayoutLimitTests: XCTestCase {
    func testOnlyAFinitePositiveMaxWidthIsUsed() {
        for bad in [0, -5, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertNil(DashboardNode(type: "column", maxWidth: bad).layoutMaxWidth, "\(bad)")
        }
        XCTAssertNil(DashboardNode(type: "column").layoutMaxWidth)
        XCTAssertEqual(DashboardNode(type: "column", maxWidth: 768).layoutMaxWidth, 768)
    }

    func testOnlyCenterCentersTheNode() {
        XCTAssertTrue(DashboardNode(type: "column", alignSelf: "center").centersSelf)
        XCTAssertFalse(DashboardNode(type: "column", alignSelf: "start").centersSelf)
        XCTAssertFalse(DashboardNode(type: "column").centersSelf)
    }

    func testTheKeysRoundTripThroughWireJSON() throws {
        let node = DashboardNode(type: "column", maxWidth: 768, alignSelf: "center")
        let data = try WireJSON.makeEncoder().encode(node)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"maxWidth\""))
        XCTAssertTrue(json.contains("\"alignSelf\""))
        XCTAssertEqual(try WireJSON.makeDecoder().decode(DashboardNode.self, from: data), node)
    }

    func testJSONWithoutTheKeysDecodesToNil() throws {
        let node = try WireJSON.makeDecoder().decode(DashboardNode.self, from: Data(#"{"type":"column"}"#.utf8))
        XCTAssertNil(node.maxWidth)
        XCTAssertNil(node.alignSelf)
    }
}
