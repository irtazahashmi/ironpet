import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

/// S2 of #801: a key press while a long reply streams into a 1,000 item chat costs the main thread under 16 ms.
@MainActor
final class StreamingReplyKeyPressTests: XCTestCase {
    override func setUpWithError() throws { try CISkip.unlessLocal() }

    private func spin(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
    }

    func testKeyPressDuringAStreamStaysUnderOneFrame() async {
        let harness = ChatHarness()
        harness.session.items = (0..<1000).map { index in
            index % 2 == 0 ? .init(kind: .user("Question \(index)")) : .init(kind: .assistant("Answer \(index) with **markdown** and a `snippet`."))
        }
        harness.session.items.append(.init(kind: .assistant("")))
        await harness.model.settle()
        let view = NSHostingView(rootView: ChatView(session: harness.model).frame(width: 520, height: 640))
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 640)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        spin(1)

        let streaming = harness.session.items.count - 1
        let stream = Task { @MainActor in
            var text = ""
            for i in 0..<6000 {
                text += "word\(i) "
                if i % 40 == 39 { text += "\n\n" }
                harness.session.items[streaming].kind = .assistant(text)
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
        spin(2)
        var costs: [Double] = []
        for character in "the quick brown fox jumps over" {
            // What one key does on the main thread: the model changes, then the window lays out and draws.
            let start = CACurrentMediaTime()
            harness.model.input += String(character)
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            costs.append((CACurrentMediaTime() - start) * 1000)
            spin(0.1)
        }
        stream.cancel()
        let sorted = costs.sorted()
        let median = sorted[sorted.count / 2]
        print("PERF key during stream: median \(String(format: "%.1f", median)) ms, worst \(String(format: "%.1f", sorted.last ?? 0)) ms over \(costs.count) keys")
        XCTAssertLessThan(median, 16, "median key press \(median) ms, all \(costs)")
        window.close()
    }
}
