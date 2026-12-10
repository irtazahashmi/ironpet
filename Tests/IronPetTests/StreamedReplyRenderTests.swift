import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// S11 of #801: a reply that streamed in renders exactly as the same finished reply laid out in one go (which is how main renders
/// it): its text, selection, copy and find highlights.
@MainActor
final class StreamedReplyRenderTests: XCTestCase {
    private let reply = """
    Intro paragraph one with `code`, **bold** and a path /tmp/x.

    Second paragraph with a [link](https://example.com).

    - one
    - [x] two
      - nested

    ```swift
    let a = 1

    let b = 2
    ```

    > quoted text
    > over two lines

    | name | value |
    |------|-------|
    | item | 1 |

    ---

    1. first
    2. second

    Last paragraph.
    """

    private func spin(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }

    private func textViews(in view: NSView) -> [ChatTextView] {
        (view as? ChatTextView).map { [$0] } ?? view.subviews.flatMap { textViews(in: $0) }
    }

    /// A window showing the reply as `MarkdownView` draws it. `steps` feeds the text in pieces through the same view.
    private func show(_ text: String, in steps: Int, find: ChatFind.RowHighlight? = nil) -> (NSWindow, [ChatTextView]) {
        let host = NSHostingView(rootView: MarkdownView(text: "", find: find).frame(width: 500))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 900)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        let characters = Array(text)
        let size = max(1, characters.count / steps)
        var end = 0
        while end < characters.count {
            end = min(characters.count, end + size)
            host.rootView = MarkdownView(text: String(characters[..<end]), find: find).frame(width: 500)
            host.layoutSubtreeIfNeeded()
            spin(0.005)
        }
        spin(0.1)
        host.layoutSubtreeIfNeeded()
        return (window, textViews(in: host))
    }

    private func copied(_ view: ChatTextView) -> String? {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes(view.writablePasteboardTypes, owner: nil)
        guard view.writeSelection(to: board, types: view.writablePasteboardTypes) else { return nil }
        return board.string(forType: .string)
    }

    func testStreamedReplyHasTheTextViewsOfAOneShotRender() {
        let (streamedWindow, streamed) = show(reply, in: 60)
        let (freshWindow, fresh) = show(reply, in: 1)
        defer { streamedWindow.close(); freshWindow.close() }
        XCTAssertEqual(streamed.count, fresh.count)
        XCTAssertGreaterThanOrEqual(fresh.count, 2)
        for (a, b) in zip(streamed, fresh) {
            XCTAssertTrue(a.textStorage?.isEqual(to: b.textStorage ?? NSTextStorage()) == true, "text view differs: \(a.string.debugDescription)")
            XCTAssertEqual(a.frame.height, b.frame.height, accuracy: 0.5)
        }
    }

    func testSelectionAcrossTwoParagraphsSelectAllAndCopyMatch() {
        let (streamedWindow, streamed) = show(reply, in: 60)
        let (freshWindow, fresh) = show(reply, in: 1)
        defer { streamedWindow.close(); freshWindow.close() }
        for views in [streamed, fresh] {
            guard let first = views.first else { return XCTFail("no text view") }
            let text = first.string as NSString
            let start = text.range(of: "paragraph one").location
            let end = text.range(of: "Second paragraph").upperBound
            first.setSelectedRange(NSRange(location: start, length: end - start))
        }
        XCTAssertEqual(copied(streamed[0]), copied(fresh[0]))
        XCTAssertEqual(copied(streamed[0]), "paragraph one with code, bold and a path /tmp/x.\nSecond paragraph")
        for (a, b) in zip(streamed, fresh) {
            a.setSelectedRange(NSRange(location: 0, length: a.string.utf16.count))
            b.setSelectedRange(NSRange(location: 0, length: b.string.utf16.count))
            XCTAssertEqual(copied(a), copied(b))
        }
        XCTAssertEqual(copied(streamed[0])?.contains("- [x] two"), true)
    }

    func testFindHighlightsMatch() {
        let find = ChatFind.RowHighlight(query: "paragraph", current: ChatFind.Match(item: UUID(), segment: 1, occurrence: 0))
        let (streamedWindow, streamed) = show(reply, in: 60, find: find)
        let (freshWindow, fresh) = show(reply, in: 1, find: find)
        defer { streamedWindow.close(); freshWindow.close() }
        XCTAssertEqual(streamed.count, fresh.count)
        for (a, b) in zip(streamed, fresh) {
            XCTAssertTrue(a.textStorage?.isEqual(to: b.textStorage ?? NSTextStorage()) == true)
        }
        let storage = streamed[0].textStorage
        var marked = 0
        storage?.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: storage?.length ?? 0)) { value, _, _ in if value != nil { marked += 1 } }
        XCTAssertGreaterThanOrEqual(marked, 2, "the matches are highlighted")
    }
}
