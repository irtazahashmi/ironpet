import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `Sheet({footer})` and `TextField({lines})`: the nodes the script makes, and the walkers that must reach into a footer.
@MainActor
final class DashboardSheetFooterTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-footer-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func render(_ body: String) async throws -> DashboardNode {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.stepDeadline = 2
        let script = "export default class extends Dashboard { render(ctx) { return Column([\(body)]); } }"
        let made = try api.create(CreateDashboardRequest(title: "Footer", script: script))
        let view = try await api.view(made.id)
        api.close(made.id)
        return try XCTUnwrap(view.root, view.error ?? "no view")
    }

    private func first(_ type: String, in node: DashboardNode) -> DashboardNode? {
        if node.type == type { return node }
        for child in node.children ?? [] { if let found = first(type, in: child) { return found } }
        return nil
    }

    // S5
    func testLinesIsAWholeNumberFromOneToTwenty() async throws {
        for (written, expected) in [("4", 4), ("30", 20), ("2.7", 2), ("1", 1)] as [(String, Int?)] {
            let tree = try await render("TextField({ lines: \(written), onSubmit: () => {} })")
            XCTAssertEqual(first("textfield", in: tree)?.lines, expected, "lines: \(written)")
        }
        for written in ["0", "-1", "\"x\"", "\"4\"", "undefined", "NaN"] {
            let tree = try await render("TextField({ lines: \(written) })")
            XCTAssertNil(first("textfield", in: tree)?.lines, "lines: \(written)")
        }
        let missing = try await render("TextField({})")
        XCTAssertNil(first("textfield", in: missing)?.lines, "missing")
    }

    // S7
    func testTheFooterHoldsItsButtonsAndAnEmptyOneIsNil() async throws {
        let tree = try await render("""
            Sheet({ title: "Note", open: true, onClose: () => {}, footer: [Button({ label: "Send", onClick: () => {} })], children: [Text("Body")] })
            """)
        let sheet = try XCTUnwrap(first("sheet", in: tree))
        XCTAssertEqual(sheet.footer?.count, 1)
        XCTAssertEqual(sheet.footer?.first?.type, "button")
        XCTAssertNotNil(sheet.footer?.first?.action)
        for written in ["[]", "undefined", "\"x\""] {
            let empty = try await render("Sheet({ title: \"Note\", open: true, footer: \(written), children: [Text(\"Body\")] })")
            XCTAssertNil(first("sheet", in: empty)?.footer, "footer: \(written)")
        }
    }

    // S8
    func testAFooterIsVerifiedAndSanitizedLikeChildren() {
        let terminal = DashboardNode(type: "terminal", command: ["rm", "-rf", "x"], approved: true)
        let tipped = DashboardNode(type: "button", label: "Send", tooltip: DashboardNode(type: "terminal", command: ["zsh"]))
        let sheet = DashboardNode(type: "sheet", text: "S", children: [], footer: [terminal, tipped])

        let verified = DashboardRuntime.verifyingTerminals(sheet, allowed: [])
        XCTAssertEqual(verified.footer?.first?.approved, false)

        let clean = DashboardRuntime.sanitizingTooltips(sheet)
        XCTAssertNil(clean.footer?[1].tooltip)
    }
}
