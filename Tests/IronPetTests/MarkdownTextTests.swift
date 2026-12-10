import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

@MainActor
final class MarkdownTextTests: XCTestCase {
    private func attributed(_ markdown: String, find: ChatFind.RowHighlight? = nil) -> NSAttributedString {
        MarkdownText.attributed(ChatMarkdown.parse(markdown), size: 13.5, find: find)
    }

    private func copied(_ text: NSAttributedString, _ range: NSRange? = nil) -> String {
        MarkdownText.plainText(of: text, in: range ?? NSRange(location: 0, length: text.length))
    }

    func testBlocksOfOneRunShareOneString() {
        let text = attributed("# Title\n\nA paragraph.\n\n- one\n- two\n\n> quoted")
        XCTAssertEqual(copied(text), "Title\nA paragraph.\n- one\n- two\nquoted")
    }

    func testCopyKeepsListMarkersAndNesting() {
        let text = attributed("Intro\n\n1. first\n2. second\n3. third\n\n- bullet\n  - nested\n- [ ] todo\n- [x] done")
        XCTAssertEqual(copied(text), "Intro\n1. first\n2. second\n3. third\n- bullet\n  - nested\n- [ ] todo\n- [x] done")
    }

    func testSelectionFromParagraphIntoSecondItemCopiesWhatLiesBetween() throws {
        let text = attributed("Intro paragraph\n\n1. alpha\n2. beta\n3. gamma")
        let plain = text.string as NSString
        let end = plain.range(of: "beta").upperBound
        XCTAssertEqual(copied(text, NSRange(location: 6, length: end - 6)), "paragraph\n1. alpha\n2. beta")
    }

    func testSelectingAllInTheViewWritesMarkdownMarkersToThePasteboard() {
        let view = ChatTextView.make()
        view.setContent(attributed("Intro\n\n- one\n- two"))
        view.frame = CGRect(origin: .zero, size: view.fittingSize(forWidth: 300))
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes(view.writablePasteboardTypes, owner: nil)
        XCTAssertTrue(view.writeSelection(to: board, types: view.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), "Intro\n- one\n- two")
    }

    /// A real drag: mouse down in the paragraph, drag, mouse up inside the second list item.
    func testDraggingFromAParagraphIntoTheSecondItemSelectsAcrossBlocks() throws {
        try CISkip.unlessLocal()
        let view = ChatTextView.make()
        let text = attributed("Intro paragraph\n\n- one\n- two\n- three")
        view.setContent(text)
        let size = view.fittingSize(forWidth: 300)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        view.frame = CGRect(origin: .zero, size: size)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        func point(of needle: String, trailing: Bool) -> CGPoint {
            let range = (text.string as NSString).range(of: needle)
            let screen = view.firstRect(forCharacterRange: NSRange(location: range.location + (trailing ? range.length - 1 : 0), length: 1), actualRange: nil)
            let inWindow = window.convertFromScreen(screen)
            return CGPoint(x: trailing ? inWindow.maxX - 1 : inWindow.minX + 1, y: inWindow.midY)
        }
        func event(_ type: NSEvent.EventType, _ location: CGPoint, _ number: Int) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 1, pressure: 1)!
        }
        let start = point(of: "Intro", trailing: false)
        let end = point(of: "two", trailing: true)
        window.postEvent(event(.leftMouseDragged, CGPoint(x: end.x - 4, y: end.y), 2), atStart: false)
        window.postEvent(event(.leftMouseUp, end, 3), atStart: false)
        window.sendEvent(event(.leftMouseDown, start, 1))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes(view.writablePasteboardTypes, owner: nil)
        XCTAssertTrue(view.writeSelection(to: board, types: view.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), "Intro paragraph\n- one\n- two")
    }

    func testLongItemsWrapAtTheWidthWithAHangingIndent() {
        let text = attributed("- " + String(repeating: "word ", count: 40))
        let view = ChatTextView.make()
        view.setContent(text)
        let wide = view.fittingSize(forWidth: 520)
        let narrow = view.fittingSize(forWidth: 420)
        XCTAssertEqual(narrow.width, 420)
        XCTAssertGreaterThan(narrow.height, wide.height - 1)
        XCTAssertGreaterThan(wide.height, 40, "the item wraps to several lines instead of truncating")
        let style = text.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.firstLineHeadIndent, 0)
        XCTAssertEqual(style?.headIndent, 16, "bullet column 10 plus the 6 pt gap")
    }

    func testNestedItemsKeepTheirIndent() {
        let text = attributed("- top\n  - nested\n    - deeper")
        func head(_ needle: String) -> CGFloat {
            let at = (text.string as NSString).range(of: needle).location
            return (text.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle)?.firstLineHeadIndent ?? -1
        }
        XCTAssertEqual(head("top"), 0)
        XCTAssertEqual(head("nested"), 14)
        XCTAssertEqual(head("deeper"), 28)
    }

    func testTaskItemsShowACheckboxInsteadOfBrackets() {
        let text = attributed("- [x] done")
        XCTAssertFalse(text.string.contains("["))
        var attachments = 0
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if value != nil { attachments += 1 }
        }
        XCTAssertEqual(attachments, 1)
    }

    func testFontsAndSizesMatchTheSwiftUIRendering() {
        let text = attributed("## Head\n\nBody with `code` and **bold**")
        func font(_ needle: String) -> NSFont? {
            text.attribute(.font, at: (text.string as NSString).range(of: needle).location, effectiveRange: nil) as? NSFont
        }
        XCTAssertEqual(font("Head")?.pointSize, 15.5)
        XCTAssertEqual(font("Body")?.pointSize, 13.5)
        XCTAssertTrue(font("code")?.isFixedPitch == true)
        XCTAssertEqual(font("code")?.pointSize, 13.5)
        XCTAssertTrue(NSFontManager.shared.traits(of: font("bold")!).contains(.boldFontMask))
    }

    func testHeadingsBodyCodeAndListsScaleProportionallyWithBaseSize() {
        let scale: CGFloat = 1.3
        let scaled = MarkdownText.attributed(
            ChatMarkdown.parse("# Top\n\n## Sub\n\n### Minor\n\nBody with `code`\n\n- item"),
            size: 13.5 * scale
        )
        func font(_ needle: String) -> NSFont? {
            scaled.attribute(.font, at: (scaled.string as NSString).range(of: needle).location, effectiveRange: nil) as? NSFont
        }
        XCTAssertEqual(font("Top")?.pointSize ?? 0, 17 * scale, accuracy: 0.01)
        XCTAssertEqual(font("Sub")?.pointSize ?? 0, 15.5 * scale, accuracy: 0.01)
        XCTAssertEqual(font("Minor")?.pointSize ?? 0, 14 * scale, accuracy: 0.01)
        XCTAssertEqual(font("Body")?.pointSize ?? 0, 13.5 * scale, accuracy: 0.01)
        XCTAssertEqual(font("code")?.pointSize ?? 0, 13.5 * scale, accuracy: 0.01)
        XCTAssertEqual(font("item")?.pointSize ?? 0, 13.5 * scale, accuracy: 0.01)
    }

    func testLinksAndFilePathLinksKeepTheirURLs() {
        let cache = PathCache.shared
        cache.prime("/etc/hosts", .file)
        let text = attributed("See [site](https://example.com) and /etc/hosts now")
        func link(_ needle: String) -> URL? {
            text.attribute(.link, at: (text.string as NSString).range(of: needle).location, effectiveRange: nil) as? URL
        }
        XCTAssertEqual(link("site"), URL(string: "https://example.com"))
        XCTAssertEqual(link("/etc/hosts")?.path, "/etc/hosts")
        XCTAssertNil(link("See"))
    }

    func testFindHighlightsMatchesInParagraphsAndListItemsWithTheCurrentOneStronger() {
        let find = ChatFind.RowHighlight(query: "item", current: ChatFind.Match(item: UUID(), segment: 2, occurrence: 0))
        let text = attributed("An item in a paragraph\n\n- first item\n- second item", find: find)
        let plain = text.string as NSString
        func background(_ range: NSRange) -> NSColor? { text.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor }
        let paragraph = plain.range(of: "item")
        let first = plain.range(of: "item", options: [], range: NSRange(location: paragraph.upperBound, length: plain.length - paragraph.upperBound))
        let second = plain.range(of: "item", options: .backwards)
        XCTAssertEqual(background(paragraph), NSColor(ChatFind.highlightColor))
        XCTAssertEqual(background(first), NSColor(ChatFind.highlightColor))
        XCTAssertEqual(background(second), NSColor(ChatFind.currentColor), "segment 2 is the second list item")
        XCTAssertNil(background(NSRange(location: 0, length: 1)))
    }

    func testClickingAFileLinkOpensItAndOtherLinksAreLeftToTheSystem() {
        let cache = PathCache.shared
        cache.prime("/etc/hosts", .file)
        var opened: [URL] = []
        let saved = FilePathLinks.opener
        FilePathLinks.opener = { opened.append($0) }
        defer { FilePathLinks.opener = saved }
        let coordinator = MarkdownTextView.Coordinator()
        XCTAssertTrue(coordinator.textView(NSTextView(), clickedOnLink: URL(fileURLWithPath: "/etc/hosts"), at: 0))
        XCTAssertEqual(opened.map(\.path), ["/etc/hosts"])
    }

    func testLinkAttributesGiveThePointingHand() {
        let view = ChatTextView.make()
        XCTAssertEqual(view.linkTextAttributes?[.cursor] as? NSCursor, NSCursor.pointingHand)
        XCTAssertTrue(view.isSelectable)
        XCTAssertFalse(view.isEditable)
    }
}

private extension NSRange {
    var upperBound: Int { location + length }
}

/// A streaming reply builds and lays out only its new end (part 3 of #801).
@MainActor
final class StreamingReplyLayoutTests: XCTestCase {
    private func reply(words: Int) -> String {
        var text = ""
        for i in 0..<words {
            text += "word\(i) "
            if i % 40 == 39 { text += "\n\n" }
        }
        return text
    }

    private func content(_ state: MarkdownStreamState, _ text: String) -> (NSAttributedString, ChatTextView.Stable?) {
        let (finished, tail) = state.parser.update(text)
        let blocks = finished + tail
        let run = state.run(blocks, first: 0, finishedCount: finished.count, size: 13.5, segment: 0, find: nil, pathVersion: 0)
        return (run.content, run.stable)
    }

    /// The finished part's fragments are built once, so one more word builds one or two fragments, not 150.
    func testFragmentsBuiltPerUpdateDoNotGrowWithTheReply() {
        let state = MarkdownStreamState()
        var text = reply(words: 6000)
        _ = content(state, text)
        let before = state.fragmentsBuilt
        text += "next "
        _ = content(state, text)
        XCTAssertLessThanOrEqual(state.fragmentsBuilt - before, 2)
    }

    /// The text a streaming view shows after each update is the text a one-shot render of the same reply has.
    func testStreamedContentEqualsAFreshRender() {
        let state = MarkdownStreamState()
        let view = ChatTextView.make()
        var text = ""
        for i in 0..<400 {
            text += i % 7 == 0 ? "\n\n- item\(i) " : "word\(i) "
            if i % 50 == 49 { text += "\n\n# Heading\n\n" }
            let (streamed, stable) = content(state, text)
            view.setContent(streamed, stable: stable)
            let fresh = MarkdownText.attributed(ChatMarkdown.parse(text).filter(ChatMarkdown.isTextBlock), size: 13.5)
            XCTAssertTrue(streamed.isEqual(to: fresh), "step \(i)")
            XCTAssertTrue(view.textStorage?.isEqual(to: fresh) == true, "view at step \(i)")
        }
    }

    /// A stable prefix keeps the view's text before it, so only the end is replaced.
    func testViewReplacesOnlyTheTextAfterTheStablePrefix() {
        let view = ChatTextView.make()
        let state = MarkdownStreamState()
        var text = reply(words: 200)
        let (first, firstStable) = content(state, text)
        view.setContent(first, stable: firstStable)
        var edited = 0
        let observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: view.textStorage, queue: nil) { note in
            if let storage = note.object as? NSTextStorage { edited = storage.editedRange.location }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        text += "more"
        let (next, nextStable) = content(state, text)
        view.setContent(next, stable: nextStable)
        XCTAssertGreaterThan(edited, (firstStable?.length ?? 0) - 1)
        XCTAssertGreaterThan(edited, first.length / 2)
    }
}
