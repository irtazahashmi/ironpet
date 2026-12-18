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

    private func done(_ summary: String, _ outcome: String? = "done") -> DesktopToolCall {
        var args: [String: Any] = ["summary": summary]
        if let outcome { args["outcome"] = outcome }
        return DesktopToolCall(name: "done", args: args)
    }

    private let open = DesktopToolCall(name: "open_url", args: ["url": "https://youtube.com"])

    // S90
    func testADoneInTheTurnOfAnActionIsHeldOnceAndTheSecondEndsTheRequest() async {
        let (result, provider, screen) = await run([[open, done("Opened.")], [done("Opened YouTube.")]])
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, "Opened YouTube.")
        XCTAssertEqual(provider.histories.count, 2, "one extra turn")
        XCTAssertEqual(screen.performed.map(\.name), ["open_url"], "no screenshot call was made for the check")
        XCTAssertEqual(provider.screens.count, 2, "the next request carries the current screen")
        let held = provider.histories[1].flatMap { message -> [String] in
            if case .results(let results, _) = message { return results.map(\.outcome.text) }
            return []
        }
        XCTAssertTrue(held.contains { $0.hasPrefix(DesktopAgent.deferredDoneText) }, held.joined(separator: " / "))
    }

    // S91
    func testADoneIsNotHeldWithoutAnActionAfterOneHoldOrWithAnotherOutcome() async {
        let read = DesktopToolCall(name: "list_windows", args: [:])
        let (reads, readProvider, _) = await run([[read, done("Two windows.")]])
        XCTAssertEqual(reads.kind, .done)
        XCTAssertEqual(readProvider.histories.count, 1)

        let (twice, twiceProvider, _) = await run([[open, done("Opened.")], [open, done("Opened again.")]])
        XCTAssertEqual(twice.kind, .done)
        XCTAssertEqual(twiceProvider.histories.count, 2, "the second done in the same request is not held")

        let (partial, partialProvider, _) = await run([[open, done("Opened the wrong profile.", "partial")]])
        XCTAssertEqual(partial.kind, .failed)
        XCTAssertEqual(partialProvider.histories.count, 1)

        let (alone, aloneProvider, _) = await run([[done("Nothing to do.")]])
        XCTAssertEqual(alone.kind, .done)
        XCTAssertEqual(aloneProvider.histories.count, 1)
    }

    func testMenuBarWithoutANameIsAReadAndWithANameIsAnAction() async {
        let list = DesktopToolCall(name: "menu_bar", args: [:])
        XCTAssertFalse(DesktopAgent.shouldDeferDone(outcome: nil, results: [.init(call: list, outcome: DesktopToolResult(text: "ok"))]))
        let named = DesktopToolCall(name: "menu_bar", args: ["name": "Wi-Fi"])
        XCTAssertTrue(DesktopAgent.shouldDeferDone(outcome: "done", results: [.init(call: named, outcome: DesktopToolResult(text: "ok"))]))
        XCTAssertFalse(DesktopAgent.shouldDeferDone(outcome: "failed", results: [.init(call: named, outcome: DesktopToolResult(text: "ok"))]))
    }

    // S92 (the words that do not depend on the picture)
    func testThePromptTellsTheModelToCheckAndNoLongerToSkipTheCheck() async {
        let prompt = DesktopAgentPrompt.system
        XCTAssertFalse(prompt.contains("Do not wait for the new tree just to confirm"))
        XCTAssertTrue(prompt.contains("Check your work before done."))
        XCTAssertTrue(prompt.contains("Compare the current screen (picture and elements) with what the user asked"))
        XCTAssertFalse(prompt.contains("Use screenshot only when the tree cannot tell you what you need"))
        XCTAssertTrue(prompt.contains("find it in the picture and click_at it"))
        XCTAssertTrue(prompt.contains("Browser profiles: use open_url with profile"))
        XCTAssertTrue(prompt.contains("Menu bar icons: menu_bar lists them."))
        XCTAssertTrue(prompt.contains("Transcripts mishear key names"))
        let open = DesktopAgentTools.all.first { $0.name == "open_url" }
        XCTAssertNotNil(open?.properties["profile"])
    }

    // S93
    private let localState = Data(#"{"profile":{"info_cache":{"Default":{"name":"Aleksandar"},"Profile 1":{"name":"Work"}}}}"#.utf8)

    func testTheProfilesAreReadAndMatched() async {
        let profiles = DesktopBrowserProfiles.parse(localState: localState)
        XCTAssertEqual(profiles, [.init(directory: "Default", name: "Aleksandar"), .init(directory: "Profile 1", name: "Work")])
        XCTAssertEqual(DesktopBrowserProfiles.match("work", profiles: profiles, front: nil), .profile(profiles[1]))
        XCTAssertEqual(DesktopBrowserProfiles.match("my other profile", profiles: profiles, front: "YouTube - Aleksandar"), .profile(profiles[1]))
        XCTAssertEqual(DesktopBrowserProfiles.match("other", profiles: profiles, front: "Inbox - Work"), .profile(profiles[0]))
        XCTAssertEqual(DesktopBrowserProfiles.match("school", profiles: profiles, front: nil), .unknown(["Aleksandar", "Work"]))
        let three = profiles + [.init(directory: "Profile 2", name: "Home")]
        XCTAssertEqual(DesktopBrowserProfiles.match("other", profiles: three, front: "Aleksandar"), .ambiguous(["Work", "Home"]))
        XCTAssertEqual(DesktopBrowserProfiles.parse(localState: Data("nope".utf8)), [])
    }
}
