import XCTest
@testable import IronPetKit

/// Inbox mention links on the phone (#728): the runs the Mac sends, what an older Mac leaves out, and the link a tap opens.
final class InboxMentionRunsTests: XCTestCase {
    private func decode(_ json: String) throws -> RemoteSuggestion {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(RemoteSuggestion.self, from: Data(json.utf8))
    }

    func testRunsDecodeAndTheMentionsAreLinks() throws {
        let item = try decode("""
        {"id":"a","title":"For IronPet, ok","created":0,"title_runs":[{"text":"For "},{"text":"IronPet","page":"page_1"},{"text":", ok"}]}
        """)
        XCTAssertTrue(item.hasMentions)
        let title = item.linkedTitle
        XCTAssertEqual(String(title.characters), "For IronPet, ok", "the rest of the text is unchanged")
        let links = title.runs.compactMap { run in run.link.map { (String(title[run.range].characters), $0) } }
        XCTAssertEqual(links.map(\.0), ["IronPet"])
        XCTAssertEqual(links.first.flatMap { MemoryMentionLink.page(from: $0.1) }, "page_1")
    }

    func testAnItemWithNoRunsIsPlainText() throws {
        let item = try decode(#"{"id":"a","title":"Buy milk","created":0,"notes":" Two litres \n"}"#)
        XCTAssertFalse(item.hasMentions)
        XCTAssertEqual(String(item.linkedTitle.characters), "Buy milk")
        XCTAssertTrue(item.linkedTitle.runs.allSatisfy { $0.link == nil })
        XCTAssertEqual(String(item.linkedNotes.characters), "Two litres")
    }

    func testRunsThatDoNotJoinToTheTextAreIgnored() throws {
        let item = try decode(#"{"id":"a","title":"Ask Ana","created":0,"title_runs":[{"text":"Other","page":"page_1"}]}"#)
        XCTAssertEqual(String(item.linkedTitle.characters), "Ask Ana")
        XCTAssertTrue(item.linkedTitle.runs.allSatisfy { $0.link == nil })
    }

    func testNotesRunsAreTrimmedLikeTheNotes() throws {
        let item = try decode("""
        {"id":"a","title":"t","created":0,"notes":"\\nAsk IronPet\\n","notes_runs":[{"text":"\\nAsk "},{"text":"IronPet","page":"page_1"},{"text":"\\n"}]}
        """)
        XCTAssertEqual(String(item.linkedNotes.characters), "Ask IronPet")
        XCTAssertEqual(item.linkedNotes.runs.filter { $0.link != nil }.count, 1)
    }

    func testAnItemWithRunsRoundTripsAndOneWithoutAddsNoKeys() throws {
        let plain = try decode(#"{"id":"a","title":"Buy milk","created":0}"#)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        XCTAssertNil(object["title_runs"])
        let linked = RemoteSuggestion(id: "b", title: "Ask Ana", titleRuns: [RemoteTextRun(text: "Ask "), RemoteTextRun(text: "Ana", page: "page_2")])
        XCTAssertEqual(try JSONDecoder().decode(RemoteSuggestion.self, from: JSONEncoder().encode(linked)).titleRuns, linked.titleRuns)
    }

    func testAnOlderMacSendsNoInboxListOnAMemoryPage() throws {
        let json = #"{"id":"page_1","type":"project","type_label":"Project","title":"IronPet","aliases":[],"identifiers":[],"facts":[],"earlier":[],"link_groups":[]}"#
        let page = try JSONDecoder().decode(RemoteMemoryPage.self, from: Data(json.utf8))
        XCTAssertTrue(page.inbox.isEmpty)
    }

    func testAMemoryPageDecodesItsInboxList() throws {
        let json = #"{"id":"page_1","type":"project","type_label":"Project","title":"IronPet","aliases":[],"identifiers":[],"facts":[],"earlier":[],"link_groups":[],"inbox":[{"id":"t1","title":"Ship IronPet"}]}"#
        let page = try JSONDecoder().decode(RemoteMemoryPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.inbox, [RemoteMemoryInboxItem(id: "t1", title: "Ship IronPet")])
    }

    func testTheMentionLinkRoundTripsAndOtherAddressesAreNotMentions() throws {
        let url = try XCTUnwrap(MemoryMentionLink.url(page: "page_a b&c"))
        XCTAssertEqual(MemoryMentionLink.page(from: url), "page_a b&c")
        XCTAssertNil(MemoryMentionLink.page(from: URL(string: "https://example.com")!))
    }
}
