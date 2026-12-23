import Foundation
import IronPetKit
import Testing
@testable import IronPetRemote

@Suite struct FilePathLinkingTests {
    private func links(_ text: String, enabled: Bool = true) -> [(text: String, url: URL)] {
        let linked = ChatMarkdown.inline(text).linkingFilePaths(enabled)
        return linked.runs.compactMap { run in run.link.map { (String(linked[run.range].characters), $0) } }
    }

    @Test func aNamedLinkToAMacFileOpensItsPreview() throws {
        let found = links("[Screen 1](/Users/dev/demo-app/screen-1.png) is the design.")
        #expect(found.count == 1)
        #expect(found[0].text == "Screen 1")
        #expect(ChatFilePaths.path(from: found[0].url) == "/Users/dev/demo-app/screen-1.png")
    }

    @Test func aSpaceAndALineNumberSurvive() throws {
        let found = links("[a](</Users/x/a b.swift:12>) and [b](/Users/x/c%20d.png)")
        #expect(found.compactMap { ChatFilePaths.path(from: $0.url) } == ["/Users/x/a b.swift", "/Users/x/c d.png"])
    }

    @Test func otherLinksStayAsTheyAre() throws {
        let text = "[w](https://example.com) [m](mailto:a@b.c) [r](ironpet://task_9f3c1e) [d](docs/a.md)"
        let before = ChatMarkdown.inline(text).runs.compactMap(\.link)
        let after = links(text).map(\.url)
        #expect(after == before)
        #expect(after.count == 4)
        #expect(after.allSatisfy { ChatFilePaths.path(from: $0) == nil })
    }

    @Test func turnedOffLeavesTheLinkAlone() throws {
        let found = links("[Screen 1](/Users/dev/demo-app/screen-1.png)", enabled: false)
        #expect(found.map(\.url.absoluteString) == ["/Users/dev/demo-app/screen-1.png"])
    }

    @Test func theLinkIsWrittenOnceAndABarePathStillLinks() throws {
        let found = links("[Screen 1](/Users/dev/a.png) and /Users/dev/b.png")
        #expect(found.compactMap { ChatFilePaths.path(from: $0.url) } == ["/Users/dev/a.png", "/Users/dev/b.png"])
    }

    @Test func listTaskTableAndHeadingTextMapsTheSame() throws {
        let block = "[A](/Users/x/a.png)"
        let blocks = ChatMarkdown.parse("- \(block)\n- [ ] \(block)\n\n# \(block)\n\n| h |\n|---|\n| \(block) |\n")
        var texts: [String] = []
        for case .list(_, let items) in blocks { texts += items.map { $0.task?.text ?? $0.text } }
        for case .heading(_, let text) in blocks { texts.append(text) }
        #expect(texts.count >= 3)
        for text in texts {
            let found = links(text)
            #expect(found.compactMap { ChatFilePaths.path(from: $0.url) } == ["/Users/x/a.png"], "\(text)")
        }
    }
}
