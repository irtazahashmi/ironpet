import XCTest
@testable import IronPetKit

final class ChatFilePathsTests: XCTestCase {
    private func paths(_ text: String, home: String? = nil) -> [String] { ChatFilePaths.detect(in: text, home: home).map(\.path) }

    func testDetectionLeavesTheTildeForTheMacWhenThePhoneHasNoHome() {
        XCTAssertEqual(paths("see ~/.ironpet/config.json now"), ["~/.ironpet/config.json"])
        XCTAssertEqual(paths("see ~/.ironpet/config.json now", home: "/Users/a"), ["/Users/a/.ironpet/config.json"])
    }

    func testDetectionTable() {
        let cases: [(String, [String])] = [
            ("open /Users/a/b/brief.md now", ["/Users/a/b/brief.md"]),
            ("a /tmp/x/y.txt, b", ["/tmp/x/y.txt"]),
            ("`/tmp/x/y.txt`", ["/tmp/x/y.txt"]),
            ("/Users/a/ChatSession.swift:644", ["/Users/a/ChatSession.swift"]),
            ("/tmp/my\\ dir/a\\ b.md ok", ["/tmp/my dir/a b.md"]),
            ("file:///tmp/a%20b/c.md", ["/tmp/a b/c.md"]),
            ("/tmp", []),
            ("https://example.com/a/b", []),
            ("docs/cv.md and a/b/c", []),
        ]
        for (text, expected) in cases { XCTAssertEqual(paths(text), expected, text) }
    }

    func testTheLinkCarriesThePathExactlyAndOnlyOurSchemeIsRead() throws {
        for path in ["/Users/a/b/brief.md", "/tmp/my dir/a b+c&d#e.md", "~/x/ü.txt"] {
            let url = try XCTUnwrap(ChatFilePaths.link(forPath: path))
            XCTAssertEqual(url.scheme, "ironpet-file")
            XCTAssertEqual(ChatFilePaths.path(from: url), path)
        }
        XCTAssertNil(ChatFilePaths.path(from: URL(string: "https://example.com/?path=/etc/passwd")!))
        XCTAssertNil(ChatFilePaths.path(from: URL(string: "file:///etc/passwd")!))
    }

    func testPreviewKnowsAnImageFromTextAndSaysWhenItIsCut() {
        let text = RemoteFilePreview(path: "/a/b/notes.md", contentType: "text/plain; charset=utf-8", data: Data("héllo".utf8), truncated: true)
        XCTAssertEqual(text.name, "notes.md")
        XCTAssertEqual(text.text, "héllo")
        XCTAssertFalse(text.isImage)
        let image = RemoteFilePreview(path: "/a/shot.png", contentType: "image/png", data: Data([1, 2]), truncated: false)
        XCTAssertTrue(image.isImage)
        XCTAssertNil(image.text)
        XCTAssertNil(RemoteFilePreview(path: "/a/blob.bin", contentType: "application/octet-stream", data: Data([0x50, 0x4B, 0, 3]), truncated: false).text)
    }

    func testPDFAndMarkdownKinds() {
        let pdf = RemoteFilePreview(path: "/a/Report.PDF", contentType: "application/pdf", data: Data("%PDF-1.4".utf8), truncated: false)
        XCTAssertTrue(pdf.isPDF)
        XCTAssertNil(pdf.text)
        XCTAssertFalse(pdf.isMarkdown)
        XCTAssertTrue(RemoteFilePreview(path: "/a/README.MD", contentType: "text/plain; charset=utf-8", data: Data("# hi".utf8), truncated: false).isMarkdown)
        XCTAssertFalse(RemoteFilePreview(path: "/a/notes.txt", contentType: "text/plain; charset=utf-8", data: Data("hi".utf8), truncated: false).isMarkdown)
        for name in ["/a/index.html", "/a/Page.HTM"] {
            XCTAssertTrue(RemoteFilePreview(path: name, contentType: "text/plain; charset=utf-8", data: Data("<p>x</p>".utf8), truncated: false).isHTML, name)
        }
        XCTAssertFalse(RemoteFilePreview(path: "/a/notes.md", contentType: "text/plain", data: Data(), truncated: false).isHTML)
    }

    #if canImport(Darwin)
    /// The link a named Markdown link `[a](<target>)` gets from `AttributedString(markdown:)`, the way the chat parses it.
    private func linkTarget(_ target: String) throws -> URL {
        let text = try AttributedString(markdown: "[a](<\(target)>)", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return try XCTUnwrap(text.runs.compactMap(\.link).first, target)
    }

    func testANamedLinkToAMacFileGivesItsPath() throws {
        let cases: [(String, String)] = [
            ("~/Desktop/a.png", "~/Desktop/a.png"),
            ("file:///Users/x/a%20b.png", "/Users/x/a b.png"),
            ("/Users/x/a b.png", "/Users/x/a b.png"),
            ("/Users/x/a%20b.png", "/Users/x/a b.png"),
            ("/Users/x/%C3%A9t%C3%A9.png", "/Users/x/été.png"),
            ("/Users/x/main.swift:12", "/Users/x/main.swift"),
            ("/Users/x/main.swift:12:3", "/Users/x/main.swift"),
        ]
        for (target, expected) in cases { XCTAssertEqual(ChatFilePaths.path(fromLinkTarget: try linkTarget(target)), expected, target) }
    }

    func testANamedLinkToAnythingElseIsNotAFile() throws {
        for target in ["https://example.com", "mailto:a@b.c", "ironpet://task_9f3c1e", "docs/a.md", "/tmp", "~/", "//host/a/b"] {
            XCTAssertNil(ChatFilePaths.path(fromLinkTarget: try linkTarget(target)), target)
        }
    }

    func testANamedLinkAndThePlainPathMakeTheSamePreviewLink() throws {
        let named = try XCTUnwrap(ChatFilePaths.path(fromLinkTarget: try linkTarget("/Users/x/gone.png")))
        let plain = try XCTUnwrap(ChatFilePaths.detect(in: "see /Users/x/gone.png", home: nil).first?.path)
        XCTAssertEqual(ChatFilePaths.link(forPath: named), ChatFilePaths.link(forPath: plain))
    }
    #endif
}
