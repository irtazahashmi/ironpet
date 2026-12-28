import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

/// A row whose content changes its own height, such as an expanded tool run, always gets its new height in the table.
@MainActor
final class TranscriptRowHeightTests: XCTestCase {
    private final class Box: ObservableObject { @Published var height: CGFloat = 40 }

    private struct Probe: View {
        @ObservedObject var box: Box
        var body: some View { Color.blue.frame(height: box.height) }
    }

    /// The window the test spins for: an invisible window gets no display cycle of its own.
    private var window: NSWindow?

    /// Waits without blocking the main queue: a nested run loop does not run the blocks the coordinator queues there.
    private func spin(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try? await Task.sleep(nanoseconds: 5_000_000)
            window?.contentView?.layoutSubtreeIfNeeded()
            window?.displayIfNeeded()
            CATransaction.flush()
        }
    }

    private func table(in view: NSView) -> NSTableView? {
        if let found = view as? NSTableView { return found }
        for sub in view.subviews { if let found = table(in: sub) { return found } }
        return nil
    }

    /// A real window, so SwiftUI updates the rows as it does in the app.
    private func open(_ harness: ChatHarness) async -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 520, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(session: harness.model))
        window.ignoresMouseEvents = true
        window.level = .normal
        window.orderFrontRegardless()
        self.window = window
        await spin(1.2)
        return window
    }

    /// The row's height without the gap the table keeps below it.
    private func rowHeight(_ table: NSTableView, _ row: Int) -> CGFloat {
        table.rect(ofRow: row).height - table.intercellSpacing.height
    }

    private func toolChat() -> ChatHarness {
        let harness = ChatHarness()
        harness.session.items = [
            .init(kind: .user("Run it")),
            .init(kind: .tool("Ran `ls`", ok: true)),
            .init(kind: .assistant("Done.")),
        ]
        return harness
    }

    /// Opens the tool run the way a find match inside it does.
    private func expandByFind(_ harness: ChatHarness) {
        harness.model.testFind = ChatViewModel.TestFind(query: "ls", steps: 1)
    }

    /// Tells the table the row changed its height, as the hosting view does in the app. A hosting view in a test window
    /// does not send it by itself.
    private func notify(_ table: NSTableView, _ row: Int) {
        (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell)?.host.invalidateIntrinsicContentSize()
    }

    /// Sets the probe's height and tells the hosting view, as SwiftUI does when a row changes its own height.
    private func change(_ box: Box, _ height: CGFloat, _ probe: (table: NSTableView, row: Int, coordinator: TranscriptCoordinator)) {
        box.height = height
        guard let cell = probe.table.view(atColumn: 0, row: probe.row, makeIfNecessary: false) as? TranscriptCell else { return }
        cell.host.layoutSubtreeIfNeeded()
        cell.host.invalidateIntrinsicContentSize()
    }

    /// The row of the tool run, with the probe in its place so a test sets its height.
    private func probeRow(_ view: NSView, _ box: Box) -> (table: NSTableView, row: Int, coordinator: TranscriptCoordinator)? {
        guard let table = table(in: view), let coordinator = table.delegate as? TranscriptCoordinator else { return nil }
        let row = 1
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell else { return nil }
        cell.host.rootView = AnyView(Probe(box: box).frame(maxWidth: .infinity))
        return (table, row, coordinator)
    }

    func testHeightChangedWhileSettlingIsMeasuredAfterwards() async throws {
        let harness = toolChat()
        await harness.model.settle()
        let window = await open(harness)
        defer { window.orderOut(nil) }
        let view: NSView = try XCTUnwrap(window.contentView)
        let box = Box()
        let probe = try XCTUnwrap(probeRow(view, box), "no table row to drive")
        await spin(0.3)
        probe.coordinator.settling = true
        change(box, 160, probe)
        await spin(0.2)
        probe.coordinator.settling = false
        await spin(0.4)
        XCTAssertEqual(rowHeight(probe.table, probe.row), 160, accuracy: 1, "the height change was dropped")
    }

    func testHeightChangedRightAfterAMeasurementIsMeasuredToo() async throws {
        let harness = toolChat()
        await harness.model.settle()
        let window = await open(harness)
        defer { window.orderOut(nil) }
        let view: NSView = try XCTUnwrap(window.contentView)
        let box = Box()
        let probe = try XCTUnwrap(probeRow(view, box), "no table row to drive")
        await spin(0.3)
        change(box, 100, probe)
        // Wait for the first measurement, then change the height again inside its 0.05 s window.
        let end = Date().addingTimeInterval(1)
        while abs(rowHeight(probe.table, probe.row) - 100) > 1, Date() < end { await Task.yield() }
        change(box, 220, probe)
        await spin(0.5)
        XCTAssertEqual(rowHeight(probe.table, probe.row), 220, accuracy: 1, "the second change was dropped")
    }

    func testToolRunExpandsAndCollapsesToItsFittingHeight() async throws {
        let harness = toolChat()
        await harness.model.settle()
        let window = await open(harness)
        defer { window.orderOut(nil) }
        let view: NSView = try XCTUnwrap(window.contentView)
        let table = try XCTUnwrap(table(in: view))
        let row = 1
        func heights() throws -> (cell: CGFloat, row: CGFloat) {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell)
            return (ceil(cell.host.intrinsicContentSize.height), rowHeight(table, row))
        }
        let collapsed = try heights()
        XCTAssertEqual(collapsed.row, collapsed.cell, accuracy: 1)
        for round in 0..<2 {
            NotificationCenter.default.post(name: ChatView.toggleToolRunsForTesting, object: nil)
            await spin(0.3)
            notify(table, row)
            await spin(0.5)
            let open = try heights()
            XCTAssertGreaterThan(open.cell, collapsed.cell, "round \(round): the toggle did not open the tool run")
            XCTAssertEqual(open.row, open.cell, accuracy: 1, "round \(round): expanded row height")
            // The header is the first line of the cell and a hosting view has no subviews to measure. It lies inside the row
            // when the row keeps at least the height of the collapsed run, the header alone.
            XCTAssertGreaterThanOrEqual(open.row, collapsed.row, "round \(round): the row is shorter than its header")
            NotificationCenter.default.post(name: ChatView.toggleToolRunsForTesting, object: nil)
            await spin(0.3)
            notify(table, row)
            await spin(0.5)
            let closed = try heights()
            XCTAssertEqual(closed.cell, collapsed.cell, accuracy: 1, "round \(round): collapsed content")
            XCTAssertEqual(closed.row, closed.cell, accuracy: 1, "round \(round): collapsed row height")
        }
    }

    func testToolRunExpandedWhileAReplyStreamsEndsAtItsFullHeight() async throws {
        let harness = toolChat()
        harness.session.items.append(.init(kind: .assistant("")))
        await harness.model.settle()
        let window = await open(harness)
        defer { window.orderOut(nil) }
        let view: NSView = try XCTUnwrap(window.contentView)
        let table = try XCTUnwrap(table(in: view))
        let row = 1
        let collapsed = rowHeight(table, row)
        expandByFind(harness)
        let streaming = harness.session.items.count - 1
        for step in 0..<15 {
            harness.session.items[streaming].kind = .assistant(String(repeating: "word ", count: step * 4 + 1))
            await harness.model.settle()
            // The row reports its new height while the reply streams below it, inside and outside the 0.05 s window.
            notify(table, row)
            await spin(step % 3 == 0 ? 0.001 : 0.06)
        }
        notify(table, row)
        await spin(0.8)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell)
        let fitting = ceil(cell.host.intrinsicContentSize.height)
        XCTAssertGreaterThan(fitting, collapsed, "the find did not open the tool run: the test does not drive the row")
        XCTAssertEqual(rowHeight(table, row), fitting, accuracy: 1)
    }

    /// Every row in the viewport has a cell with its SwiftUI content, not an empty one the table made while it resolved heights.
    private func assertViewportShowsContent(_ table: NSTableView, _ clip: NSClipView, _ when: String) {
        let range = table.rows(in: clip.bounds)
        XCTAssertGreaterThan(range.length, 0, "no rows in the viewport \(when)")
        for row in range.location..<(range.location + range.length) {
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell
            XCTAssertNotNil(cell?.rowID, "row \(row) is empty \(when)")
            XCTAssertGreaterThan(cell?.host.fittingSize.height ?? 0, 1, "row \(row) has no content \(when)")
        }
    }

    /// A reply streams into a thread of 3,000 rows after the reader scrolled through it. NSTableView resolves the heights of a long
    /// table lazily, and when the last row grows it can walk 1,500 rows and ask for a view of each one. Each view is a SwiftUI
    /// hosting view that the display cycle then lays out, which blocked the main thread for seconds.
    func testViewportShowsContentAfterAStreamAndAScrollInALongThread() async throws {
        let harness = ChatHarness()
        harness.session.items = (0..<3000).map { i in
            .init(kind: i % 2 == 0 ? .user("Question \(i)") : .assistant(String(repeating: "Answer line \(i). ", count: 1 + i % 5)))
        }
        harness.session.items.append(.init(kind: .assistant("")))
        await harness.model.settle()
        let window = await open(harness)
        defer { window.orderOut(nil) }
        let table = try XCTUnwrap(table(in: try XCTUnwrap(window.contentView)))
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        // The reader scrolls from the top to the end, so the table has resolved the heights along the way.
        for step in 0...10 {
            let range = max(0, table.frame.height - clip.bounds.height)
            clip.scroll(to: NSPoint(x: 0, y: range * Double(step) / 10))
            table.enclosingScrollView?.reflectScrolledClipView(clip)
            await spin(0.05)
        }
        await spin(0.3)
        let before = TranscriptCell.hostsMadeForTesting
        let streaming = harness.session.items.count - 1
        var text = ""
        for step in 0..<1200 {
            text += step % 40 == 39 ? "word\n\n" : "word "
            harness.session.items[streaming].kind = .assistant(text)
            await harness.model.settle()
            if step % 10 == 0 { await spin(0.002) }
        }
        await spin(0.3)
        let made = TranscriptCell.hostsMadeForTesting - before
        XCTAssertLessThan(made, 300, "the stream made \(made) SwiftUI row views for a viewport of about 20 rows")
        assertViewportShowsContent(table, clip, "after the stream")
        // The reader scrolls up and back down: every row that comes into the viewport shows its content.
        for fraction in [0.5, 0.2, 0.9, 1.0] {
            clip.scroll(to: NSPoint(x: 0, y: max(0, table.frame.height - clip.bounds.height) * fraction))
            table.enclosingScrollView?.reflectScrolledClipView(clip)
            await spin(0.3)
            assertViewportShowsContent(table, clip, "after a scroll to \(fraction)")
        }
    }

    /// While the table resolves heights for a change we told it, it asks for a view of each row it walks past. Those get no
    /// SwiftUI view, and the rows in the viewport get theirs afterwards. This is the seam of the 1,500-view pass that blocked the
    /// main thread for seconds; the table's own walk is not deterministic enough for a test.
    func testRowsTheTableWalksPastWhileResolvingHeightsGetNoSwiftUIView() async throws {
        let harness = ChatHarness()
        harness.session.items = (0..<400).map { i in .init(kind: i % 2 == 0 ? .user("Question \(i)") : .assistant("Answer \(i).")) }
        await harness.model.settle()
        let window = await open(harness)
        defer { window.orderOut(nil) }
        let table = try XCTUnwrap(table(in: try XCTUnwrap(window.contentView)))
        let coordinator = try XCTUnwrap(table.delegate as? TranscriptCoordinator)
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        let before = TranscriptCell.hostsMadeForTesting
        coordinator.resolvingHeights += 1
        for row in 100..<300 {
            let cell = try XCTUnwrap(coordinator.tableView(table, viewFor: nil, row: row) as? TranscriptCell)
            XCTAssertNil(cell.rowID, "row \(row) got content while the table resolved heights")
        }
        coordinator.resolvingHeights -= 1
        XCTAssertLessThan(TranscriptCell.hostsMadeForTesting - before, 5, "200 rows made SwiftUI views while the table resolved heights")
        coordinator.fillVisibleCells()
        assertViewportShowsContent(table, clip, "after the heights were resolved")
    }
}
