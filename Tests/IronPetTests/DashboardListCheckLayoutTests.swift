import AppKit
import IronPetKit
import SwiftUI
import XCTest

/// The check circle of a list item and the natural width of a toggle in a row (S3, S4, S5).
@MainActor
final class DashboardListCheckLayoutTests: XCTestCase {
    private func size(_ node: DashboardNode, width: CGFloat? = nil) -> CGSize {
        let view = AnyView(DashboardNodeView(node: node) { _ in }.frame(width: width))
        return NSHostingView(rootView: width == nil ? AnyView(view.fixedSize()) : view).fittingSize
    }

    private func list(check: Bool) -> DashboardNode {
        func item(_ title: String, _ symbol: String?) -> DashboardNode {
            DashboardNode(type: "item", text: title, symbol: symbol, check: check ? DashboardItemCheck(checked: false, action: "k") : nil)
        }
        return DashboardNode(type: "list", children: [item("First", nil), item("Second", "star")])
    }

    func testAListWithoutCheckKeepsItsSize() {
        let fitting = size(list(check: false))
        // Recorded on origin/main before the change.
        XCTAssertEqual(fitting.width, 107, accuracy: 0.5)
        XCTAssertEqual(fitting.height, 65, accuracy: 0.5)
    }

    func testAListWithCheckIsWiderThanWithout() {
        XCTAssertGreaterThan(size(list(check: true)).width, size(list(check: false)).width + 16)
    }

    func testAToggleInARowTakesItsNaturalWidth() {
        let toggle = DashboardNode(type: "toggle", label: "On", value: "true", action: "t")
        let row = DashboardNode(type: "row", children: [DashboardNode(type: "text", text: "x", grow: true), toggle])
        let fitting = NSHostingView(rootView: DashboardNodeView(node: row) { _ in }.frame(width: 720)).fittingSize
        XCTAssertEqual(fitting.width, 720, accuracy: 0.5)
        let alone = NSHostingController(rootView: DashboardNodeView(node: DashboardNode(type: "row", children: [toggle])) { _ in })
            .sizeThatFits(in: CGSize(width: 720, height: 800))
        XCTAssertLessThan(alone.width, 360, "the toggle alone in a row, offered 720 pt, is well under half of it")
        let column = size(DashboardNode(type: "column", children: [toggle]), width: 720)
        XCTAssertEqual(column.width, 720, accuracy: 0.5, "a toggle in a column still fills the width")
    }

    // MARK: S4

    private func click(_ window: NSWindow, x: CGFloat, yFromTop: CGFloat) {
        let point = NSPoint(x: x, y: window.contentView!.bounds.height - yFromTop)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                window.sendEvent(event)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func testTheCircleSendsTheCheckActionOnceAndTheTitleSendsTheRowAction() {
        var sent: [String] = []
        let node = DashboardNode(type: "list", children: [
            DashboardNode(type: "item", text: "Write the notes", action: "row", check: DashboardItemCheck(checked: false, action: "check")),
        ])
        let host = NSHostingView(rootView: DashboardNodeView(node: node) { sent.append($0) }.frame(width: 400, alignment: .topLeading))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        click(window, x: 18, yFromTop: 16)
        click(window, x: 18, yFromTop: 16)
        XCTAssertEqual(sent, ["check"], "the circle sends the check action, and a second tap while filled sends nothing")
        click(window, x: 120, yFromTop: 16)
        XCTAssertEqual(sent, ["check", "row"], "the title sends the row action")
    }
}
