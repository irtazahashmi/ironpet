import IronPetKit
import SwiftUI
import XCTest
@testable import IronPetRemote

/// The chat list builds the rows on screen and a buffer, follows the end while a reply streams, keeps the reader's place when older
/// rows go in above or a row changes in place, and lays every row out at its content's height.
@MainActor
final class ChatListTests: XCTestCase {
    struct TestRow: Identifiable, Equatable {
        let id: String
        var text: String
        var height: CGFloat { CGFloat(40 + (Int(id.dropFirst()) ?? 0) % 7 * 25) }
    }

    @MainActor
    final class Model {
        let controller: ChatListController<TestRow, AnyView>
        let cell: (TestRow) -> AnyView
        var rows: [TestRow] { didSet { push() } }
        var shown: [String] = []
        var obscuredFromY: CGFloat? { didSet { controller.obscuredFromY = obscuredFromY } }
        var followsEnd = true { didSet { controller.followsEnd = followsEnd } }
        var context: AnyHashable = 0
        var environment = EnvironmentValues()
        var frames: [String: CGRect] { controller.builtFrames() }

        init(rows: [TestRow], controller: ChatListController<TestRow, AnyView>, cell: @escaping (TestRow) -> AnyView) {
            self.rows = rows
            self.controller = controller
            self.cell = cell
        }

        func push() {
            controller.update(rows: rows, context: context, environment: environment, content: cell)
            controller.view.layoutIfNeeded()
        }
    }

    struct Harness {
        let window: UIWindow
        let model: Model
        let handle: ChatListHandle
        let controller: ChatListController<TestRow, AnyView>
    }

    static func plain(_ row: TestRow) -> AnyView {
        AnyView(Text(row.text).frame(maxWidth: .infinity, minHeight: row.text.hasPrefix("tall") ? CGFloat(row.text.count) * 20 : row.height, alignment: .leading))
    }

    private func harness(_ rows: [TestRow], cell: @escaping (TestRow) -> AnyView = ChatListTests.plain) async -> Harness {
        let handle = ChatListHandle()
        let controller = ChatListController<TestRow, AnyView>(handle: handle)
        let model = Model(rows: rows, controller: controller, cell: cell)
        controller.movingRows = ["older"]
        controller.onWillShow = { [weak model] id in model?.shown.append(id) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.safeInsets = UIEdgeInsets(top: 100, left: 0, bottom: 120, right: 0)
        model.push()
        await settle()
        return Harness(window: window, model: model, handle: handle, controller: controller)
    }

    private func rows(_ range: ClosedRange<Int>) -> [TestRow] { range.map { TestRow(id: "r\($0)", text: "Row \($0)") } }
    private func settle(_ seconds: Double = 0.4) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private func scrollView(_ harness: Harness) throws -> UIScrollView { try XCTUnwrap(harness.handle.scrollViewForTests) }

    /// The rows whose frames lie inside the visible area, by top edge.
    private func visible(_ harness: Harness) -> [(id: String, frame: CGRect)] {
        harness.model.frames.filter { $0.value.maxY > 100 && $0.value.minY < 724 }.map { ($0.key, $0.value) }.sorted { $0.1.minY < $1.1.minY }
    }

    // S9: the list opens on its newest row and builds only the rows on screen and a buffer.
    func testTheListOpensOnItsNewestRowAndBuildsOnlyTheRowsOnScreen() async throws {
        let harness = await harness(rows(1...150))
        XCTAssertNotNil(harness.model.frames["r150"], "the list opens on its newest row")
        XCTAssertLessThan(harness.model.frames.count, 60, "built \(harness.model.frames.count) rows of 150")
        let list = try scrollView(harness)
        XCTAssertEqual(list.contentOffset.y, ChatListHandle.bottomOffset(of: list), accuracy: 1)
    }

    // The table lists only the cells it built to accessibility, as the collection view before it did. A table lists every row by default:
    // 300 messages gave XCUI 2296 elements and 13 s per query. VoiceOver moves on past the last cell by scrolling, and the cells that
    // scroll in take their place in the list.
    func testAccessibilityListsTheBuiltCellsAndFollowsTheScroll() async throws {
        let harness = await harness(rows(1...150))
        let list = try scrollView(harness)
        func exposed() -> [UITableViewCell] { (0..<list.accessibilityElementCount()).compactMap { list.accessibilityElement(at: $0) as? UITableViewCell } }
        let first = exposed()
        let table = try XCTUnwrap(list as? UITableView)
        XCTAssertEqual(first.count, table.visibleCells.count)
        XCTAssertGreaterThan(first.count, 3)
        XCTAssertLessThan(first.count, 40, "\(first.count) of 150 rows listed")
        XCTAssertEqual(first.map { $0.frame.minY }, first.map { $0.frame.minY }.sorted(), "the cells are listed from top to bottom")
        for (position, cell) in first.enumerated() { XCTAssertEqual(list.index(ofAccessibilityElement: cell), position) }
        XCTAssertNil(list.accessibilityElement(at: first.count), "the list ends at the last built cell")
        XCTAssertEqual(list.index(ofAccessibilityElement: UITableViewCell()), NSNotFound)

        func rowsListed() -> Set<Int> { Set(exposed().compactMap { table.indexPath(for: $0)?.row }) }
        harness.handle.scroll(toRow: "r75")
        await settle(0.8)
        XCTAssertEqual(exposed().count, table.visibleCells.count)
        // The path VoiceOver takes past the last cell: a page scroll in either direction moves the list, and the cells listed are the
        // ones now on screen.
        for direction in [UIAccessibilityScrollDirection.down, .up, .down, .up] {
            let offset = list.contentOffset.y
            let listed = rowsListed()
            XCTAssertTrue(list.accessibilityScroll(direction), "the table scrolls for \(direction.rawValue)")
            await settle(0.8)
            XCTAssertNotEqual(list.contentOffset.y, offset, accuracy: 1, "a page scroll \(direction.rawValue) moved the list")
            let now = rowsListed()
            XCTAssertEqual(now, Set((table.indexPathsForVisibleRows ?? []).map(\.row)), "the cells listed are the ones on screen")
            XCTAssertNotEqual(now, listed, "other cells are listed after the scroll \(direction.rawValue)")
        }
        harness.handle.scrollToEnd()
        await settle(0.8)
        let atEnd = list.contentOffset.y
        XCTAssertFalse(list.accessibilityScroll(.down), "nothing is below the newest row")
        XCTAssertTrue(list.accessibilityScroll(.up), "the rows above show")
        XCTAssertLessThan(list.contentOffset.y, atEnd - 100, "a page scroll up moved the list up")
    }

    // VoiceOver pages up from the end: the list stays where the page scroll put it, and paging down to the end pins again.
    func testAPageScrollUpFromTheEndLeavesTheEndAndPagingDownPinsAgain() async throws {
        let harness = await harness(rows(1...150))
        let list = try scrollView(harness)
        XCTAssertTrue(harness.handle.follow.pinned)
        let atEnd = list.contentOffset.y
        XCTAssertTrue(list.accessibilityScroll(.up))
        let placed = list.contentOffset.y
        XCTAssertLessThan(placed, atEnd - 100)
        XCTAssertFalse(harness.handle.follow.pinned, "paging up unpins at once")
        await settle(0.6)
        XCTAssertEqual(list.contentOffset.y, placed, accuracy: 1, "the next layout leaves the list where the page scroll put it")
        XCTAssertFalse(harness.handle.follow.pinned)
        for _ in 0..<5 where list.accessibilityScroll(.down) { await settle(0.3) }
        XCTAssertEqual(list.contentOffset.y, ChatListHandle.bottomOffset(of: list), accuracy: 1.5)
        XCTAssertTrue(harness.handle.follow.pinned, "paging down to the end pins again")
    }

    // Text streaming into a reply that crosses the top edge keeps the reply's top in place, with or without a row below it.
    func testAReplyThatGrowsUnderTheReaderKeepsItsTopWithAndWithoutARowBelow() async throws {
        for below in [true, false] {
            var all = rows(1...29) + [TestRow(id: "r30", text: "tall" + String(repeating: "x", count: 41))]
            if below { all.append(TestRow(id: "r99", text: "Queued")) }
            let harness = await harness(all)
            let list = try scrollView(harness)
            list.contentOffset.y -= 60
            harness.handle.follow.leftTheEnd()
            await settle(0.4)
            let top = try XCTUnwrap(harness.model.frames["r30"]).minY
            XCTAssertLessThan(top, 100, "the reply crosses the top edge (below row: \(below))")
            for chunk in 1...3 {
                harness.model.rows[29].text = "tall" + String(repeating: "x", count: 41 + 3 * chunk)
                await settle(0.3)
                let now = try XCTUnwrap(harness.model.frames["r30"]).minY
                XCTAssertEqual(now, top, accuracy: 1, "the reply's top stays after chunk \(chunk) (below row: \(below))")
            }
        }
    }

    // S9: the list follows the end while a reply streams, and stops when the reader scrolls up.
    func testTheListFollowsTheEndWhileAReplyStreamsAndStopsWhenTheReaderScrollsUp() async throws {
        let harness = await harness(rows(1...30))
        let list = try scrollView(harness)
        for step in 1...6 {
            harness.model.rows[29].text = "tall" + String(repeating: "x", count: 2 * step)
            await settle(0.2)
            XCTAssertEqual(list.contentOffset.y, ChatListHandle.bottomOffset(of: list), accuracy: 1.5, "the end stays in view in step \(step)")
        }
        XCTAssertTrue(harness.handle.follow.pinned)
        // A drag cannot be made in a unit test, so the reader leaves the end the way find in chat does.
        harness.handle.scroll(toRow: "r10")
        await settle(0.8)
        XCTAssertFalse(harness.handle.follow.pinned, "scrolling up leaves the end")
        let place = list.contentOffset.y
        harness.model.rows[29].text = "tall" + String(repeating: "y", count: 40)
        await settle(0.3)
        XCTAssertEqual(list.contentOffset.y, place, accuracy: 1, "a reply that grows does not pull the reader down")
    }

    // S9: scrolling to a row that is not built shows it (find in chat).
    func testScrollingToARowThatIsNotBuiltShowsIt() async throws {
        let harness = await harness(rows(1...150))
        XCTAssertNil(harness.model.frames["r40"])
        harness.handle.scroll(toRow: "r40")
        await settle(0.6)
        let frame = try XCTUnwrap(harness.model.frames["r40"], "the row is built")
        XCTAssertGreaterThan(frame.minY, 100)
        XCTAssertLessThan(frame.maxY, 724)
        XCTAssertFalse(harness.handle.follow.pinned)
    }

    // S8
    func testOlderRowsGoInAboveWithoutMovingTheRowsTheReaderSees() async throws {
        let harness = await harness([TestRow(id: "older", text: "")] + rows(1...400))
        harness.handle.scroll(toRow: "r200")
        await settle(0.8)
        let middle = try XCTUnwrap(harness.model.frames["r200"], "the list scrolled to r200")
        XCTAssertEqual(middle.midY, 412, accuracy: 120, "r200 is in the middle of the visible area (\(middle))")
        for round in 1...3 {
            let before = visible(harness)
            XCTAssertGreaterThan(before.count, 2)
            let page = (1...30).map { TestRow(id: "p\(round)-\($0)", text: "Older \($0)") }
            harness.model.rows = [harness.model.rows[0]] + page + harness.model.rows.dropFirst()
            await settle(0.6)
            for (id, frame) in before {
                guard let after = harness.model.frames[id] else { XCTFail("\(id) is still built after page \(round)"); continue }
                XCTAssertEqual(after.minY, frame.minY, accuracy: 1, "\(id) stays where the reader sees it after page \(round)")
            }
        }
    }

    // S6 of #1171: when the row the list keeps in place leaves the list in an update, the next visible row takes over.
    func testTheNextVisibleRowKeepsItsPlaceWhenTheAnchorRowGoesAway() async throws {
        let harness = await harness(rows(1...400))
        harness.handle.scroll(toRow: "r200")
        await settle(0.6)
        let before = visible(harness)
        XCTAssertGreaterThan(before.count, 5)
        let watched = before[3]
        // The rows at the top of the screen get other ids, and 30 rows go in above them.
        var next = harness.model.rows
        for entry in before.prefix(3) {
            let index = try XCTUnwrap(next.firstIndex { $0.id == entry.id })
            next[index] = TestRow(id: "rx\(entry.id)", text: next[index].text)
        }
        harness.model.rows = (1...30).map { TestRow(id: "p\($0)", text: "Older \($0)") } + next
        await settle(0.6)
        let after = try XCTUnwrap(harness.model.frames[watched.id])
        XCTAssertEqual(after.minY, watched.frame.minY, accuracy: 1, "\(watched.id) stays where the reader sees it")
    }

    // S1 of #1171: an older page whose last step joins the first loaded row, a folded run of tool steps, moves nothing on screen and
    // loads once.
    enum GroupRow: Identifiable, Equatable {
        case older
        case group(RemoteTranscriptGroup)
        var id: String {
            switch self {
            case .older: return "older"
            case .group(let group): return group.id
            }
        }
    }

    func testAnOlderPageThatJoinsAFoldedToolRunKeepsTheMessageOnScreen() async throws {
        func item(_ number: Int) -> RemoteChatItem {
            RemoteChatItem(id: "i\(number)", kind: [50, 51].contains(number) ? "tool" : "user", date: Date(), text: "Message \(number)")
        }
        var grouper = RemoteTranscriptGrouper()
        func rows(_ range: ClosedRange<Int>) -> [GroupRow] { [.older] + grouper.update(range.map(item)).map(GroupRow.group) }
        func cell(_ row: GroupRow) -> AnyView {
            switch row {
            case .older: return AnyView(Color.clear.frame(height: 40))
            case .group(.tools): return AnyView(Color.gray.frame(height: 36))
            case .group(.item): return AnyView(Color.blue.frame(height: 90))
            }
        }
        let handle = ChatListHandle()
        let controller = ChatListController<GroupRow, AnyView>(handle: handle)
        controller.movingRows = ["older"]
        var shown: [String] = []
        controller.onWillShow = { shown.append($0) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.safeInsets = UIEdgeInsets(top: 100, left: 0, bottom: 120, right: 0)
        func push(_ rows: [GroupRow]) {
            controller.update(rows: rows, context: 0, environment: EnvironmentValues(), content: cell)
            controller.view.layoutIfNeeded()
        }
        push(rows(51...100))
        await settle()
        handle.scroll(toRow: "older")
        await settle(0.8)
        XCTAssertEqual(shown.filter { $0 == "older" }.count, 1, "the reader reached the top")
        let below = try XCTUnwrap(controller.builtFrames()["i52"], "the first message after the run is on screen")

        push(rows(1...100))
        await settle(0.8)
        let after = try XCTUnwrap(controller.builtFrames()["i52"], "the message is still built")
        XCTAssertEqual(after.minY, below.minY, accuracy: 1, "the message stays where the reader sees it")
        XCTAssertEqual(shown.filter { $0 == "older" }.count, 1, "exactly one page loads")
        XCTAssertEqual(grouper.groups.first(where: { $0.id == "i51" }).map { _ in true }, true, "the run keeps its id")
    }

    // S9: a row that changes in place keeps the reader's place (#915).
    func testRowsChangedInPlaceDoNotMoveTheRowsTheReaderSees() async throws {
        let harness = await harness(rows(1...400))
        harness.handle.scroll(toRow: "r200")
        await settle(0.6)
        for round in 1...6 {
            let before = visible(harness)
            let anchor = before[before.count / 2]
            let ids = Set(before.map(\.id))
            // Rows above and below the reader get new text and heights, and so do some on screen below the anchor.
            for index in harness.model.rows.indices where index % 5 == round % 5 {
                let id = harness.model.rows[index].id
                if ids.contains(id), (before.firstIndex { $0.id == id } ?? 0) <= before.count / 2 { continue }
                harness.model.rows[index].text = round % 2 == 0 ? "tall" + String(repeating: "x", count: 6 + round) : "Row \(index + 1) edited"
            }
            await settle(0.5)
            let after = try XCTUnwrap(harness.model.frames[anchor.id])
            XCTAssertEqual(after.minY, anchor.frame.minY, accuracy: 1, "\(anchor.id) stays where the reader sees it after change \(round)")
        }
    }

    // S9: a bar floating over the list sets where the end of the rows is, and the rows stay drawn under it, so they read through the glass (#1070).
    func testABarFloatingOverTheListKeepsTheEndRowsAboveIt() async throws {
        let harness = await harness(rows(1...40))
        harness.model.obscuredFromY = 640
        await settle(0.6)
        harness.handle.scrollToEnd()
        await settle(0.3)
        let last = try XCTUnwrap(harness.model.frames["r40"])
        XCTAssertLessThanOrEqual(last.maxY, 640 + 0.5, "the newest row ends above the bar")
        XCTAssertGreaterThan(last.maxY, 640 - 20, "and close to it")
        XCTAssertNil(harness.controller.tableView.layer.mask, "no mask hides the rows under the bar")
        harness.model.obscuredFromY = nil
        await settle(0.5)
        harness.handle.scrollToEnd()
        await settle(0.3)
        XCTAssertLessThanOrEqual(try XCTUnwrap(harness.model.frames["r40"]).maxY, 724 + 0.5)
    }

    // S9: a row reports that it shows only once the list has opened, and the row of an older page does when the reader reaches it (#839).
    func testTheRowOfAnOlderPageReportsWhenTheReaderReachesIt() async throws {
        let harness = await harness([TestRow(id: "older", text: "")] + rows(1...300))
        XCTAssertFalse(harness.model.shown.contains("older"), "the older page does not load while the list opens on its end")
        harness.handle.scroll(toRow: "older")
        await settle(0.8)
        XCTAssertTrue(harness.model.shown.contains("older"), "the reader reached the top")
    }

    private static let listMarkdown = """
    The #949 Linux orchestrator had held off starting, because the issue has no acceptance scenarios and no CI job builds the desktop app on Linux. It asked four design questions, and I answered yes to its recommendation on each:

    1. Add a Linux CI job that builds and tests the desktop app. agent-test is a Mac, so this is the only check the agents can run.
    2. Use ksni for the tray. It needs no GTK or second event loop, and on plain GNOME with no tray host there is simply no icon.
    3. On Wayland, register shortcuts through the GlobalShortcuts portal. On X11, use the X11 grab. Where neither works, Settings shows "not available on this desktop".
    4. Split it into three PRs: the CI job first, then the tray and the shortcuts in parallel.

    Testing on real KDE, GNOME and Wayland desktops is listed as untested in the PRs and the Linux docs page, not handed to you.

    - First bullet that is long enough to wrap onto a second and a third line of the phone chat at this width.
    - Second bullet that is also long enough to wrap onto a second and a third line of the phone chat.

    A paragraph after the bullets.
    """

    private static let paragraphs = (1...4).map { "Paragraph \($0) of a reply that is long enough to wrap onto several lines of the phone chat, with `code`, a link https://github.com/irtazahashmi/ironpet/issues/963 and a text that is still streaming in." }.joined(separator: "\n\n")

    private func messageRow(_ row: TestRow, size: DynamicTypeSize) -> AnyView {
        let number = Int(row.id.dropFirst()) ?? 0
        let item: RemoteChatItem
        switch number % 3 {
        case 0: item = RemoteChatItem(id: row.id, kind: "user", date: Date(), origin: "ios", text: row.text)
        case 1: item = RemoteChatItem(id: row.id, kind: "assistant", date: Date(), text: row.text)
        default: item = RemoteChatItem(id: row.id, kind: "tool", date: Date(), text: "ls")
        }
        return AnyView(MessageRow(item: item).dynamicTypeSize(size))
    }

    // S1, S2, S6 and S7: wrapped lists and paragraphs are as tall as their text, so no row overlaps the next and every gap is the same,
    // however the list scrolls, whether replies stream and new rows arrive meanwhile, at large text sizes and in German.
    func testWrappedMessagesNeverOverlapAndKeepTheirGapsWhileScrollingAndUpdating() async throws {
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility2] {
            let texts = (1...90).map { $0 % 3 == 1 ? ($0 % 2 == 1 ? Self.listMarkdown : Self.paragraphs) : $0 % 3 == 0 ? "Bitte mach weiter \($0)" : "ls" }
            let harness = await harness((1...90).map { TestRow(id: "r\($0)", text: texts[$0 - 1]) }, cell: { [self] row in messageRow(row, size: size) })
            let list = try scrollView(harness)
            var heights: [String: CGFloat] = [:]
            for step in 1...60 {
                list.contentOffset.y -= 43
                switch step % 4 {
                case 0: if let index = harness.model.rows.indices.last(where: { $0 % 3 == 0 }) { harness.model.rows[index].text += " more streamed words" }
                case 1: let next = harness.model.rows.count + 1; harness.model.rows.append(TestRow(id: "r\(next)", text: next % 3 == 1 ? Self.paragraphs : "ls"))
                default: break
                }
                await settle(0.08)
                let frames = harness.model.frames.map { ($0.key, $0.value) }.sorted { $0.1.minY < $1.1.minY }
                for (id, frame) in frames where id != "older" {
                    if let known = heights[id], !(Int(id.dropFirst()).map { $0 > 90 } ?? false) { XCTAssertEqual(frame.height, known, accuracy: 1, "\(size): \(id) changed height in step \(step)") }
                    heights[id] = frame.height
                }
                for (a, b) in zip(frames, frames.dropFirst()) {
                    XCTAssertEqual(b.1.minY - a.1.maxY, 10, accuracy: 0.6, "\(size): the gap between \(a.0) and \(b.0) in step \(step)")
                }
            }
            harness.window.isHidden = true
        }
    }


    // S1: a long message that expands keeps all of its content inside its row, the footer included.
    func testAMessageThatExpandsIsAsTallAsItsExpandedContent() async throws {
        let long = (1...60).map { "Line \($0) of a pasted log with enough words to be a real line" }.joined(separator: "\n")
        let expanded = ExpandedBox()
        let harness = await harness((1...3).map { TestRow(id: "r\($0)", text: "ls") } + [TestRow(id: "r4", text: long)], cell: { row in
            let item = RemoteChatItem(id: row.id, kind: row.id == "r4" ? "user" : "tool", date: Date(), origin: "ios", text: row.text)
            return AnyView(MessageRow(item: item, expanded: expanded.value))
        })
        let collapsed = try XCTUnwrap(harness.model.frames["r4"]).height
        expanded.value = true
        harness.model.context = 1
        harness.model.push()
        await settle(0.8)
        let frame = try XCTUnwrap(harness.model.frames["r4"])
        // The cell on screen says what height its content wants, with the 10 pt gap under it.
        let table = try XCTUnwrap(harness.handle.scrollViewForTests as? UITableView)
        let cell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 3, section: 0)))
        let wanted = ceil(cell.contentView.systemLayoutSizeFitting(CGSize(width: cell.bounds.width, height: UIView.layoutFittingCompressedSize.height), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height) - 10
        XCTAssertGreaterThan(frame.height, collapsed)
        XCTAssertEqual(frame.height, wanted, accuracy: 1, "the expanded row is as tall as its content")
        harness.window.isHidden = true
    }

    // S9: a chat shorter than the screen sits at the bottom, next to the composer.
    func testAShortListSitsAtTheBottom() async throws {
        let harness = await harness(rows(1...2))
        let last = try XCTUnwrap(harness.model.frames["r2"], "r2 is built")
        // The row ends 10 pt above the top of the bar, which is the gap under a row.
        XCTAssertEqual(last.maxY, 844 - 120 - 10, accuracy: 2)
    }

    // S9: rows that go in between rows on screen are measured, so the neighbours do not overlap them.
    func testRowsInsertedBetweenVisibleRowsAreMeasuredAgain() async throws {
        let harness = await harness(rows(1...100))
        var all = rows(1...100)
        all.insert(TestRow(id: "r200", text: "summary"), at: 99)
        harness.model.rows = all
        await settle()
        let a = try XCTUnwrap(harness.model.frames["r99"]), b = try XCTUnwrap(harness.model.frames["r200"]), c = try XCTUnwrap(harness.model.frames["r100"])
        XCTAssertEqual(b.minY - a.maxY, 10, accuracy: 0.6)
        XCTAssertEqual(c.minY - b.maxY, 10, accuracy: 0.6)
    }

    // A chat above 600 rows is measured near the screen at load. The rest is measured while the list is idle, so a reader who scrolls up
    // does not reach rows measured under the finger, where the correction that keeps the rows in place is dropped.
    func testALongChatIsMeasuredAheadOfTheReaderWhileItIsIdle() async throws {
        let harness = await harness(rows(1...1500))
        let controller = harness.controller
        for _ in 0..<40 where controller.measuredRowCount < 1500 { await settle(0.25) }
        XCTAssertEqual(controller.measuredRowCount, 1500, "every row is measured once the list was idle for a while")
        let list = try scrollView(harness)
        XCTAssertEqual(list.contentOffset.y, ChatListHandle.bottomOffset(of: list), accuracy: 1, "measuring ahead did not move the reader")
    }

    // S4: the rows on screen are made again, and never overlap, when the list gets another width or the text another size.
    private final class SizeBox { var size = DynamicTypeSize.large }

    private func assertTidy(_ harness: Harness, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let frames = harness.model.frames.filter { $0.key != "older" }.map { ($0.key, $0.value) }.sorted { $0.1.minY < $1.1.minY }
        XCTAssertGreaterThan(frames.count, 3, "\(label): rows are built", file: file, line: line)
        for (a, b) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(b.1.minY - a.1.maxY, 10, accuracy: 0.6, "\(label): the gap between \(a.0) and \(b.0)", file: file, line: line)
        }
    }

    private func wrapped() -> [TestRow] { (1...60).map { TestRow(id: "r\($0)", text: $0 % 2 == 1 ? Self.paragraphs : "ls") } }

    func testAnotherWidthOrARotationMeasuresTheRowsOnScreenAgain() async throws {
        let box = SizeBox()
        let harness = await harness(wrapped(), cell: { [self] row in messageRow(row, size: box.size) })
        assertTidy(harness, "portrait")
        let wide = harness.model.frames.mapValues(\.height)
        for (label, frame) in [("narrow", CGRect(x: 0, y: 0, width: 320, height: 844)), ("landscape", CGRect(x: 0, y: 0, width: 844, height: 390)), ("back", CGRect(x: 0, y: 0, width: 390, height: 844))] {
            harness.window.frame = frame
            harness.controller.view.setNeedsLayout()
            harness.controller.view.layoutIfNeeded()
            await settle(0.6)
            assertTidy(harness, label)
            if label == "narrow" {
                let narrow = harness.model.frames.mapValues(\.height)
                let tallerRows = narrow.filter { id, height in (wide[id] ?? .infinity) < height - 1 }
                XCTAssertFalse(tallerRows.isEmpty, "a narrower list wraps the paragraphs onto more lines")
            }
            if label == "back" {
                for (id, height) in harness.model.frames.mapValues(\.height) { if let known = wide[id] { XCTAssertEqual(height, known, accuracy: 1, "\(id) is as tall as before the turn") } }
            }
        }
        harness.window.isHidden = true
    }

    func testAnotherTextSizeMeasuresTheRowsOnScreenAgain() async throws {
        let box = SizeBox()
        let harness = await harness(wrapped(), cell: { [self] row in messageRow(row, size: box.size) })
        assertTidy(harness, "large")
        let large = harness.model.frames.mapValues(\.height)
        for size in [DynamicTypeSize.accessibility2, .xSmall] {
            box.size = size
            harness.model.environment.dynamicTypeSize = size
            harness.model.context = AnyHashable("\(size)")
            harness.model.push()
            await settle(0.6)
            assertTidy(harness, "\(size)")
            let now = harness.model.frames.mapValues(\.height)
            let common = now.keys.filter { large[$0] != nil }
            XCTAssertFalse(common.isEmpty)
            for id in common {
                if size == .accessibility2 { XCTAssertGreaterThan(now[id]!, large[id]! - 0.5, "\(id) is taller at \(size)") } else { XCTAssertLessThan(now[id]!, large[id]! + 0.5, "\(id) is shorter at \(size)") }
            }
        }
        harness.window.isHidden = true
    }

    func testAnotherColorSchemeMeasuresTheRowsOnScreenAgain() async throws {
        let box = SizeBox()
        let harness = await harness(wrapped(), cell: { [self] row in messageRow(row, size: box.size) })
        let light = harness.model.frames.mapValues(\.height)
        harness.model.environment.colorScheme = .dark
        harness.model.context = AnyHashable("dark")
        harness.model.push()
        await settle(0.6)
        assertTidy(harness, "dark")
        for (id, height) in harness.model.frames.mapValues(\.height) { if let known = light[id] { XCTAssertEqual(height, known, accuracy: 1, "\(id) keeps its height in the dark") } }
        harness.window.isHidden = true
    }

    final class ExpandedBox { var value = false }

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

/// Counts the notification observers and text interactions that the chat list makes, with a swizzle of `NSNotificationCenter` that the
/// test undoes in `tearDown`. A selectable `Text` gets a `UITextInteraction`, which registers observers and does not give them back
/// fast enough when a list measures and streams rows (issue 1192, a crash in the notification registrar after hours open).
@MainActor
final class ChatListTextInteractionTests: XCTestCase {
    private nonisolated(unsafe) static var live = NSHashTable<AnyObject>(options: [.weakMemory, .objectPointerPersonality])
    private nonisolated(unsafe) static var adds = 0
    private var originals: [(Method, IMP)] = []

    override func setUp() {
        super.setUp()
        Self.live = NSHashTable<AnyObject>(options: [.weakMemory, .objectPointerPersonality])
        Self.adds = 0
        let center: AnyClass = NSClassFromString("NSNotificationCenter")!
        typealias AddSelector = @convention(c) (AnyObject, Selector, AnyObject, Selector, NSNotification.Name?, Any?) -> Void
        let addSelector = NSSelectorFromString("addObserver:selector:name:object:")
        if let method = class_getInstanceMethod(center, addSelector) {
            let original = unsafeBitCast(method_getImplementation(method), to: AddSelector.self)
            let block: @convention(block) (AnyObject, AnyObject, Selector, NSNotification.Name?, Any?) -> Void = { center, observer, selector, name, object in
                Self.live.add(observer)
                Self.adds += 1
                original(center, addSelector, observer, selector, name, object)
            }
            originals.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
        }
        typealias AddBlock = @convention(c) (AnyObject, Selector, NSNotification.Name?, Any?, OperationQueue?, @escaping (Notification) -> Void) -> NSObjectProtocol
        let blockSelector = NSSelectorFromString("addObserverForName:object:queue:usingBlock:")
        if let method = class_getInstanceMethod(center, blockSelector) {
            let original = unsafeBitCast(method_getImplementation(method), to: AddBlock.self)
            let block: @convention(block) (AnyObject, NSNotification.Name?, Any?, OperationQueue?, @escaping (Notification) -> Void) -> NSObjectProtocol = { center, name, object, queue, using in
                let token = original(center, blockSelector, name, object, queue, using)
                Self.live.add(token)
                Self.adds += 1
                return token
            }
            originals.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
        }
    }

    override func tearDown() {
        for (method, imp) in originals { method_setImplementation(method, imp) }
        originals = []
        super.tearDown()
    }

    private struct Counts: CustomStringConvertible {
        var sizingInteractions = 0
        var cellInteractions = 0
        var sizingObservers = 0
        var cellObservers = 0
        var otherObservers = 0
        var adds = 0
        var cells = 0
        var interactions: Int { sizingInteractions + cellInteractions }
        var observers: Int { sizingObservers + cellObservers + otherObservers }
        var description: String {
            "interactions \(interactions) (sizing host \(sizingInteractions), cells \(cellInteractions)), live observers \(observers) (sizing host \(sizingObservers), cells \(cellObservers), other \(otherObservers)), total adds \(adds), built cells \(cells)"
        }
    }

    private func walk(_ view: UIView, _ visit: (UIView) -> Void) {
        visit(view)
        for child in view.subviews { walk(child, visit) }
    }

    private func counts(_ window: UIWindow, _ controller: ChatListController<ChatListTests.TestRow, AnyView>) -> Counts {
        var result = Counts()
        let sizing = controller.sizingViewForTests
        walk(window) { view in
            let n = view.interactions.filter { $0 is UITextInteraction }.count
            if view.isDescendant(of: sizing) { result.sizingInteractions += n } else { result.cellInteractions += n }
        }
        for object in Self.live.allObjects {
            if let view = object as? UIView { if view.isDescendant(of: sizing) { result.sizingObservers += 1 } else { result.cellObservers += 1 } } else { result.otherObservers += 1 }
        }
        result.adds = Self.adds
        result.cells = (controller.tableView.visibleCells).count
        return result
    }

    private func settle(_ seconds: Double = 0.1) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private static func paragraphs(_ text: String) -> [String] { text.components(separatedBy: "\n\n") }

    /// Like `MarkdownBody.plainBody`: a stack of paragraphs inside one selectable group.
    private static func selectable(_ row: ChatListTests.TestRow) -> AnyView {
        AnyView(VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(paragraphs(row.text).enumerated()), id: \.offset) { _, paragraph in Text(paragraph) }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading))
    }

    private static let body = "Paragraph of a reply that is long enough to wrap onto several lines of the phone chat, with words that keep coming in as it streams."

    private static func rows(_ count: Int) -> [ChatListTests.TestRow] {
        (1...count).map { ChatListTests.TestRow(id: "r\($0)", text: "Row \($0) \(body)\n\nSecond paragraph \($0). \(body)") }
    }

    private func start(_ rows: [ChatListTests.TestRow]) async -> (UIWindow, ChatListTests.Model, ChatListController<ChatListTests.TestRow, AnyView>) {
        let handle = ChatListHandle()
        let controller = ChatListController<ChatListTests.TestRow, AnyView>(handle: handle)
        let model = ChatListTests.Model(rows: rows, controller: controller, cell: Self.selectable)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.safeInsets = UIEdgeInsets(top: 100, left: 0, bottom: 120, right: 0)
        model.push()
        await settle(0.4)
        return (window, model, controller)
    }

    /// The swizzle sees the observers of a selectable cell. Without this the other counts prove nothing.
    func testTheCounterSeesTheObserversAndInteractionsOfASelectableCell() async throws {
        let (window, _, controller) = await start(Self.rows(3))
        let now = counts(window, controller)
        XCTAssertGreaterThan(now.adds, 0, "a selectable cell registers observers: \(now)")
        XCTAssertGreaterThan(now.cellObservers + now.otherObservers, 0, "observers are alive: \(now)")
        window.isHidden = true
    }

    // S1 of #1192: 600 selectable rows are measured, then one reply streams 2000 updates. Interactions and observers stay bounded.
    func testStreamingIntoAListOfSelectableRowsDoesNotPileUpInteractionsOrObservers() async throws {
        let (window, model, controller) = await start(Self.rows(600))
        XCTAssertEqual(controller.measuredRowCount, 600)
        var at200: Counts?
        var hosts200 = 0
        for update in 1...2000 {
            model.rows[599].text += " word\(update)"
            if update % 50 == 0 { await settle(0.03) }
            if update == 200 { await settle(0.1); at200 = counts(window, controller); hosts200 = controller.hostCountForTests }
        }
        await settle(0.2)
        let early = try XCTUnwrap(at200)
        let late = counts(window, controller)
        print("1192 S1 at 200: \(early)")
        print("1192 S1 at 2000: \(late)")
        // The allowance is the cells that can be built plus the hidden host's one row: each holds one group.
        let allowance = late.cells + 2
        XCTAssertLessThanOrEqual(late.interactions, early.interactions + allowance, "live text interactions grew. at 200: \(early). at 2000: \(late)")
        XCTAssertLessThanOrEqual(late.observers, early.observers + allowance * 8, "live observers grew. at 200: \(early). at 2000: \(late)")
        XCTAssertLessThanOrEqual(late.adds, early.adds + 200, "1800 more updates registered \(late.adds - early.adds) more observers. at 200: \(early). at 2000: \(late)")
        XCTAssertEqual(late.sizingInteractions, 0, "the hidden host builds no text interaction. at 2000: \(late)")
        XCTAssertLessThanOrEqual(controller.hostCountForTests, hosts200 + 2, "hosting controllers pile up: \(hosts200) at 200, \(controller.hostCountForTests) at 2000")
        window.isHidden = true
    }

    // S2 of #1192: a list above 600 rows is measured ahead while it is idle, and that adds no interactions or observers either.
    func testMeasuringAheadOfAnIdleLongListDoesNotPileUpInteractionsOrObservers() async throws {
        let (window, _, controller) = await start(Self.rows(1500))
        let early = counts(window, controller)
        for _ in 0..<80 where controller.measuredRowCount < 1500 { await settle(0.25) }
        XCTAssertEqual(controller.measuredRowCount, 1500)
        await settle(0.2)
        let late = counts(window, controller)
        print("1192 S2 early: \(early)")
        print("1192 S2 late: \(late)")
        let allowance = late.cells + 2
        XCTAssertLessThanOrEqual(late.interactions, early.interactions + allowance, "live text interactions grew. early: \(early). late: \(late)")
        XCTAssertLessThanOrEqual(late.observers, early.observers + allowance * 8, "live observers grew. early: \(early). late: \(late)")
        XCTAssertEqual(late.sizingInteractions, 0, "the hidden host builds no text interaction. late: \(late)")
        window.isHidden = true
    }

    // S3 of #1192: a selectable row measures as tall as its cell wants, so the list has nothing to correct.
    func testSelectableRowsAreMeasuredAsTallAsTheirCellsWantThem() async throws {
        let (window, _, controller) = await start(Self.rows(60))
        let table = controller.tableView
        var checked = 0
        for cell in table.visibleCells {
            guard let host = cell.contentView.subviews.first else { continue }
            let size = CGSize(width: cell.bounds.width, height: UIView.layoutFittingCompressedSize.height)
            let wanted = ceil(host.systemLayoutSizeFitting(size, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height)
            XCTAssertEqual(cell.bounds.height, wanted, accuracy: 0.5, "the list measured \(cell.bounds.height) and the cell wants \(wanted)")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 3)
        window.isHidden = true
    }
}
