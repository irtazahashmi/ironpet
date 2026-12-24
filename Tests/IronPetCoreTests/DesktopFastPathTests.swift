import XCTest
@testable import IronPetCore

/// S188 to S196: "a bit more" after a scroll, "open downloads" and "open my projects folder", and "type <text>", all with no model call.
@MainActor
final class DesktopFastPathTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private var fast = DesktopFastPath(appExists: { ["safari", "documents"].contains($0.lowercased()) })

    private func parse(_ text: String, memory: DesktopFastPathMemory? = nil, at offset: TimeInterval = 0) -> [DesktopToolCall]? {
        fast.parse(text, last: [], memory: memory, now: t0.addingTimeInterval(offset))
    }

    // MARK: more (S188, S189)

    func testMoreRepeatsTheLastScrollWithinFifteenSeconds() async {
        for direction in ["down", "up", "left", "right"] {
            let memory = DesktopFastPathMemory(direction: direction, at: t0)
            for phrase in ["more", "a bit more", "a little more", "scroll a little more", "Please, a bit more.", "more please"] {
                let calls = parse(phrase, memory: memory, at: 14)
                XCTAssertEqual(calls?.count, 1, phrase)
                XCTAssertEqual(calls?.first?.name, "scroll", phrase)
                XCTAssertEqual(calls?.first?.args["direction"] as? String, direction, phrase)
                XCTAssertEqual(calls?.first?.args["amount"] as? Double, 0.4, phrase)
            }
        }
    }

    func testMoreGoesToTheModelWithoutAFreshScroll() async {
        XCTAssertNil(parse("more"), "no scroll was remembered")
        let memory = DesktopFastPathMemory(direction: "down", at: t0)
        XCTAssertNil(parse("a bit more", memory: memory, at: 15), "15 seconds old")
        XCTAssertNil(parse("a bit more", memory: memory, at: 90))
        XCTAssertNotNil(parse("a bit more", memory: memory, at: 14.9))
    }

    func testScrollDownMoreKeepsItsOwnEntry() async {
        let calls = parse("scroll down more")
        XCTAssertEqual(calls?.first?.args["amount"] as? Double, 2)
        XCTAssertEqual(calls?.first?.args["direction"] as? String, "down")
    }

    // MARK: folders (S191, S192)

    func testOpenDownloadsDocumentsAndDesktopOpenTheFolderBeforeTheAppCheck() async {
        let cases: [(String, String)] = [
            ("open downloads", "Downloads"), ("open the downloads", "Downloads"), ("open my downloads", "Downloads"),
            ("open my downloads folder", "Downloads"), ("open the documents folder", "Documents"), ("open documents", "Documents"),
            ("open my documents folder", "Documents"), ("open desktop", "Desktop"), ("Open the desktop.", "Desktop"),
        ]
        for (phrase, name) in cases {
            let calls = parse(phrase)
            XCTAssertEqual(calls?.first?.name, "open_folder", phrase)
            XCTAssertEqual(calls?.first?.args["name"] as? String, name, phrase)
        }
    }

    func testAnyOtherFolderNeedsTheWordFolder() async {
        XCTAssertEqual(parse("open my projects folder")?.first?.args["name"] as? String, "projects")
        XCTAssertEqual(parse("open the old taxes folder")?.first?.args["name"] as? String, "old taxes")
        XCTAssertEqual(parse("open projects folder")?.first?.name, "open_folder")
        XCTAssertNil(parse("open my projects"), "without the word folder it may be an app")
        XCTAssertEqual(parse("open safari")?.first?.name, "open_app")
    }

    func testHomeFoldersResolveByNameOnlyDirectlyUnderHome() async {
        let home = URL(fileURLWithPath: "/Users/someone")
        let list = ["Downloads", "Documents", "Desktop", "Projects", "Old Taxes", "Library", ".ssh", "Pictures"]
        func resolve(_ name: String) -> String? { DesktopHomeFolders.resolve(name, home: home, list: list)?.path }
        XCTAssertEqual(resolve("downloads"), "/Users/someone/Downloads")
        XCTAssertEqual(resolve("Documents"), "/Users/someone/Documents")
        XCTAssertEqual(resolve("projects"), "/Users/someone/Projects")
        XCTAssertEqual(resolve("old taxes"), "/Users/someone/Old Taxes")
        XCTAssertEqual(resolve("OLD  TAXES"), "/Users/someone/Old Taxes")
        XCTAssertNil(resolve("library"), "Library is never matched")
        XCTAssertNil(resolve(".ssh"))
        XCTAssertNil(resolve("ssh") , "a hidden folder is not matched by its bare name either")
        XCTAssertNil(resolve("../etc"))
        XCTAssertNil(resolve("downloads/secret"))
        XCTAssertNil(resolve("~"))
        XCTAssertNil(resolve("nonexistent"))
        XCTAssertNil(resolve(""))
    }

    // MARK: type (S194)

    func testTypeGivesTheTranscriptTextAsTranscribed() async {
        let calls = parse("type hello, see you at 5.")
        XCTAssertEqual(calls?.count, 1)
        XCTAssertEqual(calls?.first?.name, "type_text")
        XCTAssertEqual(calls?.first?.args["text"] as? String, "hello, see you at 5.")
        XCTAssertEqual(parse("Type: Hello World.")?.first?.args["text"] as? String, "Hello World.")
    }

    func testTypeWithoutTextOrWithARiskyWordGoesToTheModel() async {
        XCTAssertNil(parse("type"))
        XCTAssertNil(parse("type "))
        XCTAssertNil(parse("type uh"))
        XCTAssertNil(parse("type in my password"))
        XCTAssertNil(parse("typewriter sounds"))
        XCTAssertFalse(DesktopFastPath.isTypeCommand("typeface"))
        XCTAssertTrue(DesktopFastPath.isTypeCommand("Type hello"))
    }

    func testATypeRequestThatNamesAFieldGoesToTheModelInsteadOfTypingTheWholeSentence() async {
        // "type hello bench in the name field" must not type "hello bench in the name field": the model finds the field and types the text.
        XCTAssertNil(parse("type hello bench in the name field"))
        XCTAssertNil(parse("Type my address into the search box."))
        XCTAssertNil(parse("type dark mode in the text field"))
        // A sentence that only has "in" or "field" as part of the text still types as spoken.
        XCTAssertEqual(parse("type meet me in the park")?.first?.args["text"] as? String, "meet me in the park")
        XCTAssertEqual(parse("type the football field is wet")?.first?.args["text"] as? String, "the football field is wet")
    }

    func testTheFillerSettingAppliesToTheTypedText() async {
        fast.removesFillers = { false }
        XCTAssertEqual(parse("type uh hello")?.first?.args["text"] as? String, "uh hello")
        fast.removesFillers = { true }
        XCTAssertEqual(parse("type uh hello")?.first?.args["text"] as? String, "hello")
    }

    func testTheActionLineHoldsTheLengthOfTypedTextAndNeverTheText() async {
        let line = DesktopConversation.describe(DesktopToolCall(name: "type_text", args: ["text": "hello, see you at 5."]))
        XCTAssertEqual(line, "type_text (20 characters)")
        XCTAssertFalse(line.contains("hello"))
    }

    // MARK: DesktopAgent (S190, S195, S196)

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var clock = Date(timeIntervalSince1970: 1_000_000)

    private func makeAgent(provider: FakeProvider? = nil) {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.now = { [unowned self] in clock }
        agent.makeProvider = { provider }
        agent.writeLog = { _ in }
    }

    private func run(_ text: String) async -> DesktopAgentResult { await agent.run(transcript: text, timing: DesktopTiming()) }

    func testAScrollThatWorkedLetsMoreRepeatItAndMoreRefreshesTheWindow() async {
        makeAgent()
        let first = await run("scroll down")
        XCTAssertEqual(first.summary, "Scrolled down.")
        clock = clock.addingTimeInterval(10)
        XCTAssertEqual(agent.parseFast("a bit more")?.first?.name, "scroll")
        let more = await run("a bit more")
        XCTAssertEqual(more.kind, .done)
        XCTAssertEqual(more.path, "fast path, no model call")
        // The second "more" comes 12 s after the first scroll and 10 s after the first "more": it only works because the first refreshed.
        clock = clock.addingTimeInterval(10)
        XCTAssertNotNil(agent.parseFast("more"))
        _ = await run("more")
        clock = clock.addingTimeInterval(10)
        XCTAssertNotNil(agent.parseFast("more"))
        XCTAssertEqual(screen.performed.map(\.name), ["scroll", "scroll", "scroll"])
        XCTAssertEqual(screen.performed.last?.args["amount"] as? Double, 0.4)
        clock = clock.addingTimeInterval(16)
        XCTAssertNil(agent.parseFast("more"), "16 s after the last scroll")
    }

    func testAFailedScrollLeavesNothingForMoreToRepeat() async {
        makeAgent()
        screen.result = { _ in DesktopToolResult(text: "error: the page did not scroll.", isError: true) }
        let result = await run("scroll down")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertNil(agent.parseFast("more"))
    }

    func testAnyOtherActionAModelTurnAStopOrEscClearsTheMemory() async {
        makeAgent()
        _ = await run("scroll down")
        XCTAssertNotNil(agent.parseFast("more"))
        _ = await run("new tab")
        XCTAssertNil(agent.parseFast("more"), "a fast-path key is another action")

        _ = await run("scroll down")
        XCTAssertNotNil(agent.parseFast("more"))
        agent.clearFastMemory()
        XCTAssertNil(agent.parseFast("more"), "Esc")

        _ = await run("scroll down")
        agent.stop(reason: "test")
        XCTAssertNil(agent.parseFast("more"), "a stop, also when nothing runs")

        _ = await run("scroll down")
        let provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "Finished."])]])
        agent.makeProvider = { provider }
        _ = await run("what is on the screen")
        XCTAssertNil(agent.parseFast("more"), "a model turn ran")
    }

    func testAModelScrollIsNotRepeatedByMore() async {
        makeAgent(provider: FakeProvider([[DesktopToolCall(name: "scroll", args: ["direction": "down"])], [DesktopToolCall(name: "done", args: ["summary": "Done."])]]))
        _ = await run("look at the page below")
        XCTAssertNil(agent.parseFast("more"))
    }

    func testTypedTextDoesNotSkipTheVoiceGate() async {
        makeAgent()
        XCTAssertNil(agent.gateBypass("type hello there", main: nil), "dictation goes through the gate")
        XCTAssertEqual(agent.gateBypass("scroll down", main: nil), "known command")
        XCTAssertEqual(agent.gateBypass("open downloads", main: nil), "known command")
    }

    func testTypingEndsWithTheShortLineAndTheActionNeverHoldsTheText() async {
        makeAgent()
        screen.tree += "\n[9] textfield \"Note\" value \"hello world.\""
        let result = await run("type hello world.")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, "Typed it.")
        XCTAssertEqual(screen.performed.first?.name, "type_text")
        XCTAssertEqual(screen.performed.first?.args["text"] as? String, "hello world.")
        let rows = agent.activity.entries(at: clock).first?.actions ?? []
        XCTAssertEqual(rows.first, "Fast path, no model call")
        XCTAssertTrue(rows.contains("type_text (12 characters)"), "\(rows)")
        XCTAssertFalse(rows.joined().contains("hello"))
    }

    func testTypingIntoAPasswordFieldTypesNothingAndSaysSoWithoutAModelCall() async {
        makeAgent()
        screen.result = { _ in DesktopToolResult(text: "error: ironpet never acts on a password field.", isError: true) }
        let result = await run("type test")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.summary, "I don't type into password fields.")
        XCTAssertEqual(result.path, "fast path, no model call")
    }

    func testEveryFastPathEndBuildsTheNoticeOfPartG() async {
        makeAgent()
        // The issue's scope changes this line on purpose: a scroll nothing confirms is "Not done", not "could not check it on screen".
        screen.result = { _ in DesktopToolResult(text: "ok", how: "fake") }
        let scroll = await run("scroll down")
        let notice = DesktopRequestOutcome(result: scroll, targetName: "Ghost").map { DesktopEndNotice.make(for: $0) }
        XCTAssertEqual(notice?.text, "Not done: the page did not move.", "the fake screen has no picture and the tool confirmed nothing")
        XCTAssertEqual(notice?.kind, .failure)
        screen.result = { _ in DesktopToolResult(text: "error: x", isError: true) }
        let failed = await run("new tab")
        let failure = DesktopRequestOutcome(result: failed, targetName: "Ghost").map { DesktopEndNotice.make(for: $0) }
        XCTAssertEqual(failure?.kind, .failure)
    }

    func testAConfirmedScrollEndsWithTheScrolledNoticeEvenWithNoPicture() async {
        makeAgent()
        screen.result = { _ in var moved = DesktopToolResult(text: "scrolled down, content moved", how: "fake"); moved.contentMoved = true; return moved }
        let scroll = await run("scroll down")
        let notice = DesktopRequestOutcome(result: scroll, targetName: "Ghost").map { DesktopEndNotice.make(for: $0) }
        XCTAssertEqual(notice?.text, "Scrolled down.")
        XCTAssertEqual(scroll.kind, .done)
    }

    func testAPageAtTheEndSaysItDidNotScroll() async {
        makeAgent()
        screen.result = { _ in DesktopToolResult(text: "error: the page did not scroll. The wheel and Page Down both left the view as it was. Click into the page first.", isError: true) }
        let scroll = await run("scroll down")
        let notice = DesktopRequestOutcome(result: scroll, targetName: "Ghost").map { DesktopEndNotice.make(for: $0) }
        XCTAssertEqual(notice?.text, "Not done: The page did not scroll.")
        XCTAssertNil(agent.parseFast("more"), "a failed scroll is not remembered")
    }
}
