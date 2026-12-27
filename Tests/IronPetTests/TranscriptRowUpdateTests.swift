import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

/// One change to a long chat rebuilds the rows that changed, not every row in the window.
@MainActor
final class TranscriptRowUpdateTests: XCTestCase {
    private func spin(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }

    private func longChat(_ count: Int) -> [ChatSession.Item] {
        (0..<count).map { index in
            guard index % 2 == 1 else { return .init(kind: .user("Question \(index)")) }
            var answer = ChatSession.Item(kind: .assistant("Answer \(index) with **markdown** and a `snippet`."))
            // Ten widgets near the end, so some are in the window while the streamed reply grows.
            if index >= count - 40, index % 4 == 1 { answer.widget = index % 8 == 1 ? ChatWidgetSamples.laptops() : ChatWidgetSamples.spend() }
            return answer
        }
    }

    private func host(_ harness: ChatHarness) -> NSHostingView<some View> {
        let view = NSHostingView(rootView: ChatView(session: harness.model).frame(width: 520, height: 640))
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 640)
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testStreamedUpdateBuildsOnlyTheChangedRow() async {
        let harness = ChatHarness()
        harness.session.items = longChat(1000)
        harness.session.items.append(.init(kind: .assistant("")))
        await harness.model.settle()
        let view = host(harness)
        spin(1)
        let streaming = harness.session.items.count - 1
        ChatView.rowBuildsForTesting = 0
        for step in 0..<20 {
            harness.session.items[streaming].kind = .assistant(String(repeating: "word ", count: step + 1))
            await harness.model.settle()
            view.layoutSubtreeIfNeeded()
            spin(0.02)
        }
        // Each update builds the streaming row. Without per-row comparison it built all rows of the window each time.
        XCTAssertGreaterThanOrEqual(ChatView.rowBuildsForTesting, 10, "the streaming row was not rebuilt: the test does not drive the view")
        XCTAssertLessThanOrEqual(ChatView.rowBuildsForTesting, 20 * 3, "builds: \(ChatView.rowBuildsForTesting)")
    }

    /// S5: a reply that streams after widgets does not draw the widget rows again.
    func testStreamedUpdateDoesNotRebuildTheWidgetRows() async {
        let harness = ChatHarness()
        harness.session.items = longChat(1000)
        harness.session.items.append(.init(kind: .assistant("")))
        XCTAssertGreaterThanOrEqual(harness.session.items.filter { $0.widget != nil }.count, 6)
        await harness.model.settle()
        let view = host(harness)
        spin(1)
        let streaming = harness.session.items.count - 1
        ChatView.rowBuildsForTesting = 0
        for step in 0..<20 {
            harness.session.items[streaming].kind = .assistant(String(repeating: "word ", count: step + 1))
            await harness.model.settle()
            view.layoutSubtreeIfNeeded()
            spin(0.02)
        }
        XCTAssertGreaterThanOrEqual(ChatView.rowBuildsForTesting, 10, "the streaming row was not rebuilt: the test does not drive the view")
        XCTAssertLessThanOrEqual(ChatView.rowBuildsForTesting, 20 * 3, "builds: \(ChatView.rowBuildsForTesting)")
    }

    func testKeyPressBuildsNoRow() async {
        let harness = ChatHarness()
        harness.session.items = longChat(1000)
        await harness.model.settle()
        let view = host(harness)
        spin(1)
        ChatView.rowBuildsForTesting = 0
        for character in "hello world" {
            harness.model.input += String(character)
            view.layoutSubtreeIfNeeded()
            spin(0.02)
        }
        XCTAssertEqual(ChatView.rowBuildsForTesting, 0)
    }
}
