import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The transcript is a recycling list: views exist for the rows near the viewport, however many items the chat holds.
@MainActor
final class TranscriptVirtualizedTests: XCTestCase {
    override func setUpWithError() throws {
        try CISkip.unlessLocal()
    }

    private func spin(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }

    private func thousand() -> [ChatSession.Item] {
        (0..<1000).map { index in
            guard index % 2 == 1 else { return .init(kind: .user("Question \(index) about the code")) }
            var answer = ChatSession.Item(kind: .assistant("Answer \(index) with **markdown**, a `snippet` and some words that wrap across the column of the chat window."))
            // Ten widgets among the answers: the limits of a long chat hold with them.
            if index % 100 == 51 { answer.widget = index % 200 == 51 ? ChatWidgetSamples.laptops() : ChatWidgetSamples.spend() }
            return answer
        }
    }

    private func scrollView(_ panel: NSPanel) -> NSScrollView? { HugeTranscriptTests.scrollView(in: panel.contentView) }

    private func open(_ items: [ChatSession.Item]) -> (ChatHarness, IronPetPanel) {
        let harness = ChatHarness()
        harness.session.items = items
        let panel = IronPetPanel.chat(harness)
        panel.setContentSize(CGSize(width: 520, height: 640))
        panel.orderFrontRegardless()
        spin(3)
        return (harness, panel)
    }

    /// S7: with 1,000 items loaded, the number of row views stays near the rows on screen. A plain VStack builds all 1,000.
    func testRowViewsAliveStayNearTheRowsOnScreen() throws {
        let before = TranscriptCell.live
        let (_, panel) = open(thousand())
        let scroll = try XCTUnwrap(scrollView(panel))
        let doc = try XCTUnwrap(scroll.documentView)
        var worst = TranscriptCell.live - before
        for fraction in [0.0, 0.5, 0.25, 1.0] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: (doc.bounds.height - scroll.contentView.bounds.height) * fraction))
            scroll.reflectScrolledClipView(scroll.contentView)
            spin(1)
            worst = max(worst, TranscriptCell.live - before)
        }
        panel.close()
        XCTAssertGreaterThan(worst, 3, "no row views were counted: the test does not drive the transcript")
        XCTAssertLessThanOrEqual(worst, 40, "row views alive at 1,000 items: \(worst)")
    }

    /// S9: a match in a row far above the visible rows, which has no view yet. Next and previous scroll to it, build it and highlight it.
    func testFindScrollsToARowThatIsNotBuilt() throws {
        var items = thousand()
        items[6].kind = .assistant("The zebra crossing is far above the end of the chat")
        items[400].kind = .assistant("another zebra in the middle")
        let (harness, panel) = open(items)
        let target = items[6].id
        func visibleTextViews() -> [UUID] {
            guard let clip = scrollView(panel)?.contentView else { return [] }
            var ids: [UUID] = []
            func walk(_ view: NSView) {
                if let text = view as? ChatTextView, let id = text.messageID,
                   view.convert(view.bounds, to: clip).intersection(clip.bounds).height > 1 { ids.append(id) }
                view.subviews.forEach(walk)
            }
            if let content = panel.contentView { walk(content) }
            return ids
        }
        XCTAssertFalse(visibleTextViews().contains(target), "the row is on screen before the search")
        panel.revealFind()
        spin(1)
        func field(_ view: NSView?) -> NSTextField? {
            guard let view else { return nil }
            if let f = view as? NSTextField, f.placeholderString == FindBar.placeholder { return f }
            for sub in view.subviews { if let f = field(sub) { return f } }
            return nil
        }
        let input = try XCTUnwrap(field(panel.contentView), "no find field")
        input.currentEditor()?.insertText("zebra")
        spin(1.5)
        // The matches in order are item 6 and item 400; the first is current, so the list moved to the far one.
        XCTAssertTrue(visibleTextViews().contains(target), "the first match was not scrolled to; visible: \(visibleTextViews().count)")
        XCTAssertTrue(harness.model.findOpen)
        panel.close()
    }

    /// Reaching the top of the loaded rows calls `loadEarlier`, the entry point that issue 806 fills in; the end of the chat does not.
    func testReachingTheTopAsksForOlderRows() throws {
        let (_, panel) = open(thousand())
        ChatView.loadEarlierCallsForTesting = 0
        spin(1)
        XCTAssertEqual(ChatView.loadEarlierCallsForTesting, 0, "asked for older rows at the end of the chat")
        let scroll = try XCTUnwrap(scrollView(panel))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
        spin(1)
        panel.close()
        XCTAssertGreaterThan(ChatView.loadEarlierCallsForTesting, 0, "did not ask for older rows at the top")
    }

    /// Mean main-thread CPU of one streamed update into a chat of `count` items, in seconds.
    private func streamedUpdateCost(items count: Int) -> Double {
        var items = thousand().prefix(count).map { $0 }
        items.append(.init(kind: .assistant("")))
        let (harness, panel) = open(items)
        harness.session.items = items
        let last = items.count - 1
        var text = ""
        var total = 0.0
        let updates = 60
        for step in 0..<updates {
            text += "token\(step) "
            // Setting the item is the model's own work; the cost under test is what the screen does about it.
            harness.session.items[last].kind = .assistant(text)
            let start = HugeTranscriptTests.threadCPU()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            total += HugeTranscriptTests.threadCPU() - start
        }
        panel.close()
        return total / Double(updates)
    }

    /// S6: what one streamed update costs does not depend on how long the chat is. The test compares a chat of 1,000 items with
    /// one of 30 on the same machine, so the budget is a ratio and holds on a slow runner. With every row of a long chat laid
    /// out, an update into the long chat costs several times what it costs into the short one.
    func testAStreamedUpdateCostsTheSameInALongChatAsInAShortOne() throws {
        _ = streamedUpdateCost(items: 30) // warms up the text and markdown caches
        let short = streamedUpdateCost(items: 30)
        let long = streamedUpdateCost(items: 1000)
        print("PERF streamed update: 30 items \(short * 1000) ms, 1,000 items \(long * 1000) ms, ratio \(long / short)")
        // A 30-item run can read as little as 0.2 ms, so the divisor has a floor of 0.6 ms: main's 4 to 5.5 ms at 1,000 items still fails.
        XCTAssertLessThanOrEqual(long, max(short, 0.0006) * 4, "one streamed update costs \(long * 1000) ms at 1,000 items and \(short * 1000) ms at 30")
    }
}
