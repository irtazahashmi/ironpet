import XCTest
@testable import IronPetKit
#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI
#endif

final class DashboardNodeIDsTests: XCTestCase {
    private func node(_ key: String?) -> DashboardNode { DashboardNode(type: "text", text: "t", key: key) }

    func testUniqueKeysAreTheIds() {
        XCTAssertEqual(DashboardNodeIDs.ids([node("a"), node("b")]), ["ka", "kb"])
    }

    func testAnInsertionAtTheTopKeepsTheIdsOfTheOtherRows() {
        let before = DashboardNodeIDs.ids([node("a"), node("b")])
        let after = DashboardNodeIDs.ids([node("new"), node("a"), node("b")])
        XCTAssertEqual(Array(after.dropFirst()), before)
    }

    func testDuplicateKeysFallBackToPositions() {
        XCTAssertEqual(DashboardNodeIDs.ids([node("a"), node("a")]), ["#0", "#1"])
    }

    func testMissingKeysGivePositions() {
        XCTAssertEqual(DashboardNodeIDs.ids([node(nil), node(nil)]), ["#0", "#1"])
        XCTAssertEqual(DashboardNodeIDs.ids([node("a"), node(nil)]), ["#0", "#1"])
    }

    func testIdentifiedFiltersBeforeNumbering() {
        let sheet = DashboardNode(type: "sheet")
        let list = DashboardNodeIDs.identified([sheet, node(nil), node(nil)]) { $0.type != "sheet" }
        XCTAssertEqual(list.map(\.id), ["#0", "#1"])
        XCTAssertEqual(list.map(\.index), [0, 1])
    }

    func testKeyRoundTripsOnTheWire() throws {
        let data = try JSONEncoder().encode(node("a"))
        XCTAssertEqual(try JSONDecoder().decode(DashboardNode.self, from: data).key, "a")
        XCTAssertNil(try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"text"}"#.utf8)).key)
    }

    #if canImport(SwiftUI) && !os(watchOS)
    func testViewsAreEqualOnNodeAndScaleAlone() {
        let a = DashboardNodeView(node: node("a"), scale: 1) { _ in }
        let b = DashboardNodeView(node: node("a"), scale: 1) { _ in }
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, DashboardNodeView(node: node("a"), scale: 2) { _ in })
        XCTAssertNotEqual(a, DashboardNodeView(node: DashboardNode(type: "text", text: "changed", key: "a"), scale: 1) { _ in })
    }
    #endif
}
