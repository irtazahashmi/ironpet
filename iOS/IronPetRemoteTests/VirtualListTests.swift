import IronPetKit
import SwiftUI
import XCTest
@testable import IronPetRemote

/// The chat list builds the rows on screen and a buffer, keeps the reader's place when older rows go in above, and remakes only the
/// rows that changed.
@MainActor
final class VirtualListTests: XCTestCase {
    struct TestRow: Identifiable, Equatable {
        let id: String
        var text: String
        var height: CGFloat { CGFloat(40 + (Int(id.dropFirst()) ?? 0) % 7 * 25) }
    }

    /// A row like an attachment whose image loads after the row built: 60 pt high at first, 110 pt after a moment.
    struct LateGrowRow: View {
        @State private var grown = false
        var body: some View {
            Color.blue.frame(maxWidth: .infinity).frame(height: grown ? 110 : 60).task {
                try? await Task.sleep(nanoseconds: 30_000_000)
                grown = true
            }
        }
    }

    private func rows(_ range: ClosedRange<Int>) -> [TestRow] { range.map { TestRow(id: "r\($0)", text: "Row \($0)") } }

    private struct Harness {
        let window: UIWindow
        let controller: VirtualListController<TestRow, AnyView>
        let stats: VirtualListStats
        let handle: VirtualListHandle
    }

    private func harness(_ rows: [TestRow], context: Int = 0, onWillShow: @escaping (String) -> Void = { _ in }) -> Harness {
        let handle = VirtualListHandle()
        let stats = VirtualListStats()
        let controller = VirtualListController<TestRow, AnyView>(handle: handle)
        controller.stats = stats
        controller.onWillShow = onWillShow
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.safeInsets = UIEdgeInsets(top: 100, left: 0, bottom: 120, right: 0)
        let harness = Harness(window: window, controller: controller, stats: stats, handle: handle)
        update(harness, rows, context: context)
        return harness
    }

    private func update(_ harness: Harness, _ rows: [TestRow], context: Int = 0) {
        harness.controller.update(rows: rows, context: context, environment: EnvironmentValues()) { row in
            row.text == "late" ? AnyView(LateGrowRow()) : AnyView(Text(row.text).frame(maxWidth: .infinity, minHeight: row.text.hasPrefix("tall") ? CGFloat(row.text.count) * 20 : row.height, alignment: .leading))
        }
        harness.controller.view.layoutIfNeeded()
    }

    /// The frame of a row in the window, or nil while it is not built.
    private func frame(_ harness: Harness, _ id: String) -> CGRect? {
        harness.controller.visibleFrame(ofRow: id)
    }

    private func settle() async { try? await Task.sleep(nanoseconds: 150_000_000) }

    // S1
    func testTwoThousandRowsBuildOnlyTheRowsOnScreenAndABuffer() async {
        let harness = harness(rows(1...2000))
        await settle()
        let built = harness.stats.configured
        XCTAssertGreaterThan(built, 0)
        XCTAssertLessThan(built, 60, "the first screen builds its rows and a buffer, not 2,000 (built \(built))")
        XCTAssertLessThan(harness.controller.collectionView.visibleCells.count, 40)
        XCTAssertNotNil(frame(harness, "r2000"), "the list opens on its newest row")

        // Scrolling a long way up builds the rows it passes, a screen at a time, and the live cells stay few.
        for step in 1...20 {
            harness.controller.collectionView.contentOffset.y -= 700
            harness.controller.view.layoutIfNeeded()
            XCTAssertLessThan(harness.controller.collectionView.visibleCells.count, 40, "step \(step)")
        }
        XCTAssertLessThan(harness.controller.collectionView.subviews.count, 60, "the collection view holds a few cells, not one per row")
        XCTAssertLessThan(harness.stats.configured, 2000 / 4, "twenty screens built far fewer rows than the list holds (built \(harness.stats.configured))")
    }

    // S2
    func testAStreamedReplyRemakesOnlyTheChangedRow() async {
        var all = rows(1...2000)
        let harness = harness(all)
        await settle()
        let before = harness.stats.configured
        for step in 1...10 {
            all[all.count - 1].text = "Row 2000 streamed \(step)"
            update(harness, all)
        }
        XCTAssertEqual(harness.stats.configured - before, 10, "each update remakes the one row that changed")
        all.append(TestRow(id: "r2001", text: "New"))
        update(harness, all)
        XCTAssertLessThanOrEqual(harness.stats.configured - before, 12, "a new row builds once")
    }

    func testAChangeOutsideTheRowsRemakesTheRowsOnScreen() async {
        let all = rows(1...500)
        let harness = harness(all)
        await settle()
        let before = harness.stats.configured
        update(harness, all, context: 1)
        let remade = harness.stats.configured - before
        XCTAssertGreaterThan(remade, 0)
        XCTAssertLessThan(remade, 40)
    }

    // S5
    func testOlderRowsGoInAboveWithoutMovingTheRowTheReaderSees() async {
        let harness = harness(rows(101...300))
        await settle()
        // Scroll up to the first rows, as a reader does before the older page loads.
        harness.handle.scroll(toRow: "r101")
        harness.controller.view.layoutIfNeeded()
        await settle()
        let watched = "r103"
        guard let before = frame(harness, watched) else { return XCTFail("\(watched) is on screen") }
        update(harness, rows(1...300))
        await settle()
        guard let after = frame(harness, watched) else { return XCTFail("\(watched) stays on screen") }
        XCTAssertEqual(after.minY, before.minY, accuracy: 1, "the row stays where it was after the older page went in")
    }

    func testTheRowOfAnOlderPageReportsWhenItWillShow() async {
        var shown: [String] = []
        var all = rows(1...100)
        all.insert(TestRow(id: "older-page", text: "spinner"), at: 0)
        let harness = harness(all, onWillShow: { shown.append($0) })
        await settle()
        XCTAssertFalse(shown.contains("older-page"))
        harness.handle.scroll(toRow: "older-page")
        harness.controller.view.layoutIfNeeded()
        XCTAssertTrue(shown.contains("older-page"))
    }

    func testABarFloatingOverTheListFadesTheRowsAndTheRowsStayAboveIt() async {
        let harness = harness(rows(1...300))
        await settle()
        let list = harness.controller
        XCTAssertNil(list.collectionView.layer.mask, "a list with no floating bar has no fade")
        let barTop: CGFloat = 700
        list.obscuredFromY = barTop
        list.view.layoutIfNeeded()
        XCTAssertTrue(list.collectionView.layer.mask === list.rowsFade, "the rows fade out under the bar")
        XCTAssertEqual(list.rowsFade.locations?.last?.doubleValue ?? 0, 1, accuracy: 0.001)
        XCTAssertFalse(list.fadeShield.isHidden, "a row faded out under the bar takes no taps")
        XCTAssertEqual(list.fadeShield.frame.minY, barTop, accuracy: 1)
        XCTAssertEqual(list.fadeShield.frame.maxY, list.view.bounds.maxY, accuracy: 1)
        XCTAssertTrue(list.view.hitTest(CGPoint(x: 100, y: barTop + 20), with: nil) === list.fadeShield, "a tap under the bar stops at the shield")
        XCTAssertFalse(list.view.hitTest(CGPoint(x: 100, y: barTop - 20), with: nil) === list.fadeShield, "a tap above the bar reaches the rows")
        XCTAssertEqual((list.rowsFade.locations?[2].doubleValue ?? 0) * Double(list.view.bounds.height), Double(barTop), accuracy: 1,
                       "the rows are gone from the top of the bar")
        await settle()
        guard let last = frame(harness, "r300") else { return XCTFail("the newest row is on screen") }
        XCTAssertLessThanOrEqual(last.maxY, barTop + 0.5, "the newest row ends above the bar (\(last))")
        // The bar grows with a longer draft, and the newest row follows it up.
        list.obscuredFromY = 600
        list.view.layoutIfNeeded()
        await settle()
        guard let moved = frame(harness, "r300") else { return XCTFail("the newest row is on screen") }
        XCTAssertLessThanOrEqual(moved.maxY, 600.5, "the newest row stays above a taller bar (\(moved))")
        list.obscuredFromY = nil
        XCTAssertNil(list.collectionView.layer.mask, "no bar, no fade")
        XCTAssertTrue(list.fadeShield.isHidden)
    }

    // S4
    func testScrollingToARowThatIsNotBuiltShowsIt() async {
        let harness = harness(rows(1...2000))
        await settle()
        XCTAssertNil(frame(harness, "r700"))
        harness.handle.scroll(toRow: "r700")
        harness.controller.view.layoutIfNeeded()
        await settle()
        guard let found = frame(harness, "r700") else { return XCTFail("r700 is on screen") }
        let visible = harness.window.bounds.insetBy(dx: 0, dy: 100)
        XCTAssertTrue(visible.contains(CGPoint(x: found.midX, y: found.midY)), "the row is in the visible area, at \(found)")
    }

    func testAShortListSitsAtTheBottom() async {
        let harness = harness(rows(1...2))
        await settle()
        guard let last = frame(harness, "r2") else { return XCTFail("r2 is built") }
        XCTAssertEqual(last.maxY, 844 - 120 - 8, accuracy: 2)
    }

    func testFindCountsMatchesInRowsThatAreNotBuilt() {
        let items = (1...2000).map { RemoteChatItem(id: "m\($0)", kind: "assistant", text: [5, 1500, 1990].contains($0) ? "the needle \($0)" : "hay \($0)") }
        let find = ChatFindState()
        find.open()
        find.query = "needle"
        find.update(items)
        XCTAssertEqual(find.matches.count, 3, "every match counts, built or not")
        XCTAssertEqual(find.current?.itemID, "m5", "find opens on the first match")
        find.step(by: 1)
        find.step(by: 1)
        XCTAssertEqual(find.current?.itemID, "m1990")
    }

    func testRowsInsertedBetweenVisibleRowsAreMeasuredAgain() async {
        let harness = harness(rows(1...100))
        await settle()
        var all = rows(1...100)
        all.insert(TestRow(id: "r200", text: "summary"), at: 99)
        update(harness, all)
        await settle()
        guard let a = frame(harness, "r99"), let b = frame(harness, "r200"), let c = frame(harness, "r100") else { return XCTFail("rows are built") }
        XCTAssertLessThanOrEqual(a.maxY, b.minY + 0.5)
        XCTAssertLessThanOrEqual(b.maxY, c.minY + 0.5)
    }

    func testRowsAboveMeasureWhileScrollingUpWithoutMovingTheRowUnderTheReader() async {
        let harness = harness(rows(1...2000))
        await settle()
        harness.handle.scroll(toRow: "r1500")
        harness.controller.view.layoutIfNeeded()
        await settle()
        let list = harness.controller.collectionView
        let step: CGFloat = 37
        var checked = 0
        for number in 1...60 {
            // The row under the reader is the first one that starts below the top bar. The row that crosses the bar measures itself
            // when it scrolls in, and its change in height moves the rows below it, so the list holds the first row that starts on screen.
            let watched = list.indexPathsForVisibleItems.sorted().compactMap { path -> (String, CGRect)? in
                guard let cell = list.cellForItem(at: path) else { return nil }
                let id = "r\(1 + path.item)"
                let frame = cell.convert(cell.bounds, to: nil)
                return frame.minY >= 100 && frame.maxY < 700 ? (id, frame) : nil
            }.first
            guard let (id, before) = watched else { return XCTFail("a row is on screen in step \(number)") }
            list.contentOffset.y -= step
            list.layoutIfNeeded()
            guard let after = frame(harness, id) else { continue }
            checked += 1
            // The rows above come into the buffer and measure themselves, which must not move this row away from the finger.
            XCTAssertEqual(after.minY - before.minY, step, accuracy: 1, "\(id) follows the finger in step \(number)")
        }
        XCTAssertGreaterThan(checked, 40)
    }

    /// Rows above the reader whose content grows after they built (an image that loads) are as tall as they grew, and no cell overlaps the next.
    func testRowsThatGrowAfterTheyBuiltDoNotOverlapWhileScrollingUp() async {
        let all = (1...2000).map { TestRow(id: "r\($0)", text: $0 % 4 == 0 ? "late" : "Row \($0)") }
        let harness = harness(all)
        await settle()
        harness.handle.scroll(toRow: "r1500")
        harness.controller.view.layoutIfNeeded()
        await settle()
        let list = harness.controller.collectionView
        for number in 1...70 {
            list.contentOffset.y -= 29
            list.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 70_000_000)
            list.layoutIfNeeded()
            let cells = list.indexPathsForVisibleItems.sorted().compactMap { path in list.cellForItem(at: path).map { (path, $0) } }
            for (path, cell) in cells {
                let expected = (path.item + 1) % 4 == 0 ? 110 : TestRow(id: "r\(1 + path.item)", text: "").height
                XCTAssertGreaterThanOrEqual(cell.frame.height, expected - 0.5, "row \(path.item) is shorter than its content (\(cell.frame.height) of \(expected)) in step \(number)")
            }
            for (a, b) in zip(cells, cells.dropFirst()) {
                XCTAssertLessThanOrEqual(a.1.frame.maxY, b.1.frame.minY + 0.5, "rows \(a.0.item) and \(b.0.item) overlap in step \(number)")
            }
        }
    }

    /// A read replaces rows while the reader scrolls (rows get new text with the same ids, a streaming row ends taller, the newest page
    /// is replaced). Rows never overlap and the row under the reader stays under the finger.
    func testRowsChangedWhileScrollingNeitherOverlapNorMoveTheReader() async {
        var all = (1...400).map { TestRow(id: "r\($0)", text: "Row \($0)") }
        let harness = harness(all)
        await settle()
        harness.handle.scroll(toRow: "r300")
        harness.controller.view.layoutIfNeeded()
        await settle()
        let list = harness.controller.collectionView
        for number in 1...60 {
            // A short scroll up, then a read lands.
            list.contentOffset.y -= 53
            list.layoutIfNeeded()
            let watched = list.indexPathsForVisibleItems.sorted().compactMap { path -> (String, CGRect)? in
                guard let cell = list.cellForItem(at: path) else { return nil }
                let frame = cell.convert(cell.bounds, to: nil)
                return frame.minY >= 100 && frame.maxY < 700 ? ("r\(1 + path.item)", frame) : nil
            }.first
            guard let (id, before) = watched else { return XCTFail("a row is on screen in step \(number)") }
            let visible = Set(list.indexPathsForVisibleItems.map { "r\(1 + $0.item)" })
            switch number % 3 {
            case 0:
                // In-place content changes: rows above and below the reader get taller or shorter, same ids.
                for index in all.indices where index % 5 == number % 5 { all[index].text = index % 2 == 0 ? "tall" + String(repeating: "x", count: 6 + number % 4) : "Row \(index + 1) edited" }
            case 1:
                // A streaming row on screen finishes taller.
                if let streaming = visible.sorted().last, let index = all.firstIndex(where: { $0.id == streaming }) { all[index].text = "tall" + String(repeating: "y", count: 8) }
            default:
                // The newest page is replaced by a read: the last 30 rows come back as new values.
                for index in all.indices.suffix(30) { all[index].text = "Row \(index + 1) read \(number)" }
            }
            update(harness, all)
            list.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 60_000_000)
            list.layoutIfNeeded()
            if let after = frame(harness, id), all.first(where: { $0.id == id }).map({ !$0.text.hasPrefix("tall") && !$0.text.hasSuffix("edited") }) ?? false {
                XCTAssertEqual(after.minY, before.minY, accuracy: 1, "\(id) stays where the reader sees it after update \(number)")
            }
            let cells = list.indexPathsForVisibleItems.sorted().compactMap { path in list.cellForItem(at: path).map { (path, $0) } }
            for (path, cell) in cells {
                let row = all[path.item]
                let expected = row.text.hasPrefix("tall") ? CGFloat(row.text.count) * 20 : row.height
                XCTAssertGreaterThanOrEqual(cell.frame.height, expected - 0.5, "row \(path.item) is shorter than its content (\(cell.frame.height) of \(expected)) after update \(number)")
            }
            for (a, b) in zip(cells, cells.dropFirst()) {
                XCTAssertLessThanOrEqual(a.1.frame.maxY, b.1.frame.minY + 0.5, "rows \(a.0.item) and \(b.0.item) overlap after update \(number)")
            }
        }
    }

    /// The height of the attachment view at the width of a chat row.
    private func attachmentHeight(photo: Data?, images: ChatImages?) -> CGFloat {
        let view = Attachment(name: "ab12cd34-shot.png", isImage: true, photo: photo, mine: false, messageID: "m1", images: images)
        return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 358, height: CGFloat.greatestFiniteMagnitude)).height
    }

    func testAnImageRowHasTheSameHeightBeforeAndAfterTheImageLoads() {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        for size in [CGSize(width: 1200, height: 800), CGSize(width: 600, height: 900), CGSize(width: 90, height: 40)] {
            let png = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                UIColor.systemTeal.setFill(); context.fill(CGRect(origin: .zero, size: size))
            }
            // The view is not in a window, so its load never starts and the chip stays as the row shows it while the image is on its way.
            let loading = attachmentHeight(photo: nil, images: ChatImages(fetch: { _ in Data() }))
            let loaded = attachmentHeight(photo: png, images: nil)
            XCTAssertEqual(loading, loaded, accuracy: 0.5, "a \(Int(size.width))x\(Int(size.height)) image changes the row height from \(loading) to \(loaded)")
        }
    }

    func testAnUnloadedImageReservesTheThumbnailHeight() {
        XCTAssertEqual(AttachmentLayout.chipHeight(isImage: true, mayLoad: true), AttachmentLayout.thumbnailHeight)
        XCTAssertEqual(AttachmentLayout.chipHeight(isImage: true, mayLoad: false), AttachmentLayout.chipMinHeight)
        XCTAssertEqual(AttachmentLayout.chipHeight(isImage: false, mayLoad: true), AttachmentLayout.chipMinHeight)
    }
}
