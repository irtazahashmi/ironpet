import XCTest
@testable import IronPetCore

/// The helper checks its work before done (S90 to S92), browser profiles (S93, S94) and the menu bar miss (S95).
@MainActor
final class DesktopCheckWorkTests: XCTestCase {
    private func run(_ script: [[DesktopToolCall]]) async -> (DesktopAgentResult, FakeProvider, FakeScreen) {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "open youtube", timing: DesktopTiming())
        return (result, provider, screen)
    }

    private func done(_ summary: String, _ outcome: String? = "done", check: String = "The page is open.") -> DesktopToolCall {
        var args: [String: Any] = ["summary": summary, "check": check]
        if let outcome { args["outcome"] = outcome }
        return DesktopToolCall(name: "done", args: args)
    }

    private let open = DesktopToolCall(name: "open_url", args: ["url": "https://youtube.com"])

    private func resultTexts(_ history: [DesktopMessage]) -> [String] {
        history.flatMap { message -> [String] in
            if case .results(let results, _) = message { return results.map(\.outcome.text) }
            return []
        }
    }

    // S90 (revised by S237 to S239)
    func testADoneInTheMessageOfAnActionIsRefusedAndTheNextTurnEndsTheRequest() async {
        let (result, provider, screen) = await run([[open, done("Opened.")], [done("Opened YouTube.", check: "The YouTube home page is in front.")]])
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, "Opened YouTube.")
        XCTAssertEqual(result.check, .passed)
        XCTAssertEqual(provider.histories.count, 2)
        XCTAssertEqual(screen.performed.map(\.name), ["open_url"], "no screenshot call was made for the check")
        XCTAssertEqual(provider.screens.count, 2, "the next request carries the current screen")
        XCTAssertTrue(resultTexts(provider.histories[1]).contains { $0.hasPrefix(DesktopEndCheck.refusalText) }, "the refusal is the done's own result")
    }

    // S91
    func testADoneIsNotRefusedAfterReadsAndTheRefusalHasNoLimitAndNoOutcomeException() async {
        let read = DesktopToolCall(name: "list_windows", args: [:])
        let (reads, readProvider, _) = await run([[read, done("Two windows.")]])
        XCTAssertEqual(reads.kind, .done)
        XCTAssertEqual(readProvider.histories.count, 1)

        let (twice, twiceProvider, _) = await run([[open, done("Opened.")], [open, done("Opened again.")], [done("Opened.", check: "YouTube is open.")]])
        XCTAssertEqual(twice.kind, .done)
        XCTAssertEqual(twiceProvider.histories.count, 3, "a second done in the message of an action is refused too")

        let (partial, partialProvider, _) = await run([[open, done("Opened the wrong profile.", "partial")],
                                                      [done("Opened the wrong profile.", "partial", check: "The Default profile shows.")]])
        XCTAssertEqual(partial.kind, .failed)
        XCTAssertEqual(partialProvider.histories.count, 2, "whatever the outcome")

        let (alone, aloneProvider, _) = await run([[done("Nothing to do.")]])
        XCTAssertEqual(alone.kind, .done)
        XCTAssertEqual(aloneProvider.histories.count, 1)
    }

    func testMenuBarWithoutANameIsAReadAndWithANameIsAnAction() async {
        let list = DesktopToolCall(name: "menu_bar", args: [:])
        XCTAssertFalse(DesktopAgent.isActing(.init(call: list, outcome: DesktopToolResult(text: "ok"))))
        let named = DesktopToolCall(name: "menu_bar", args: ["name": "Wi-Fi"])
        XCTAssertTrue(DesktopAgent.isActing(.init(call: named, outcome: DesktopToolResult(text: "ok"))))
        XCTAssertFalse(DesktopAgent.isActing(.init(call: named, outcome: DesktopToolResult(text: "error", isError: true))))
    }

    // S92 (the words that do not depend on the picture)
    func testThePromptTellsTheModelToCheckAndNoLongerToSkipTheCheck() async {
        let prompt = DesktopAgentPrompt.system
        XCTAssertFalse(prompt.contains("Do not wait for the new tree just to confirm"))
        XCTAssertTrue(prompt.contains("After your last action you get the screen once more."))
        XCTAssertTrue(prompt.contains("Never call done in the same message as an action."))
        XCTAssertTrue(prompt.contains("Compare the screen with what the user asked"))
        XCTAssertFalse(prompt.contains("Use screenshot only when the tree cannot tell you what you need"))
        XCTAssertTrue(prompt.contains("find it in the picture and click_at it"))
        XCTAssertTrue(prompt.contains("Browser profiles: use open_url with profile"))
        XCTAssertTrue(prompt.contains("Menu bar icons: menu_bar lists them."))
        XCTAssertTrue(prompt.contains("Transcripts mishear key names"))
        let open = DesktopAgentTools.all.first { $0.name == "open_url" }
        XCTAssertNotNil(open?.properties["profile"])
    }

    // S93
    private let localState = Data(#"{"profile":{"info_cache":{"Default":{"name":"Personal"},"Profile 1":{"name":"Work"}}}}"#.utf8)

    func testTheProfilesAreReadAndMatched() async {
        let profiles = DesktopBrowserProfiles.parse(localState: localState)
        XCTAssertEqual(profiles, [.init(directory: "Default", name: "Personal"), .init(directory: "Profile 1", name: "Work")])
        XCTAssertEqual(DesktopBrowserProfiles.match("work", profiles: profiles, front: nil), .profile(profiles[1]))
        XCTAssertEqual(DesktopBrowserProfiles.match("my other profile", profiles: profiles, front: "YouTube - Personal"), .profile(profiles[1]))
        XCTAssertEqual(DesktopBrowserProfiles.match("other", profiles: profiles, front: "Inbox - Work"), .profile(profiles[0]))
        XCTAssertEqual(DesktopBrowserProfiles.match("school", profiles: profiles, front: nil), .unknown(["Personal", "Work"]))
        let three = profiles + [.init(directory: "Profile 2", name: "Home")]
        XCTAssertEqual(DesktopBrowserProfiles.match("other", profiles: three, front: "Personal"), .ambiguous(["Work", "Home"]))
        XCTAssertEqual(DesktopBrowserProfiles.parse(localState: Data("nope".utf8)), [])
    }
}
