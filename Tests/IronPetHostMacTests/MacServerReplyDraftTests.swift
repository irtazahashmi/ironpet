import AppKit
import XCTest
import IronPetHostKit
import IronPetKit
@testable import IronPetCore
@testable import IronPetServer
@testable import IronPetMacServer

/// S1 of the voice extras task: the server drafts a reply for a made-up focused field with a made-up agent, under the privacy rules, and
/// writes it back. No real window, field, agent or data folder is touched.
@MainActor
final class MacServerReplyDraftTests: XCTestCase {
    private final class Field: DictationField {
        var text: String? = ""
        var selectedText: String? = ""
        var frame: CGRect? { CGRect(x: 100, y: 100, width: 300, height: 40) }
        func insert(_ text: String) -> Bool { true }
    }

    private struct FakeFocus: DictationFocusReader {
        var field: Field
        func current() -> DictationFocus { .field(field) }
    }

    private final class Spy: @unchecked Sendable {
        var reads = 0
        var prompts: [String] = []
        var delivered: [(String, DictationDelivery.Target)] = []
    }

    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack", pid: 10)

    private func makeHost() throws -> HostApp {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-mac-reply-\(UUID().uuidString)")
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setenv("IRONPET_ROOT", root.path, 1) }
        let realRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ironpet").standardizedFileURL.path
        guard Paths.root.standardizedFileURL.path != realRoot else { throw XCTSkip("Paths.root is the real \(realRoot).") }
        return try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Reply host", autoAllowPairing: true))
    }

    private func engine(_ spy: Spy, host: HostApp, app: CaptureApp? = nil, answer: String = "Ja, mache ich.") -> MacServerReplyDraft {
        let app = app ?? slack
        let engine = MacServerReplyDraft()
        engine.start(on: host) { dependencies in
            dependencies.isTrusted = { true }
            dependencies.frontmost = { app }
            dependencies.focus = FakeFocus(field: Field())
            dependencies.read = { _ in
                spy.reads += 1
                return WindowRead(app: app, title: "Thread", url: nil, root: AXNode(role: "Window", children: [
                    AXNode(role: "Group", children: ["Ana", "Kannst du morgen die Folien schicken?"].map { AXNode(role: "StaticText", value: $0) }),
                    AXNode(role: "TextArea", description: "Message", children: []),
                ]))
            }
            dependencies.draft = { prompt in
                spy.prompts.append(prompt)
                return .success(answer)
            }
            dependencies.deliver = { text, target in
                spy.delivered.append((text, target))
                return .inserted
            }
        }
        return engine
    }

    private func waitForIdle(_ engine: MacServerReplyDraft) async throws {
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(25))
            if engine.controller?.state == .idle || (engine.status()["state"] as? String) == "message" { return }
        }
        XCTFail("the draft did not finish")
    }

    func testTheReplyDraftExtensionIsRegisteredWithTheMacExtras() async {
        XCTAssertTrue(MacHostExtras.extensions.contains { $0.name == "reply-draft" })
    }

    func testAPressDraftsWithTheAgentAndWritesIntoTheField() async throws {
        let host = try makeHost()
        defer {
            AgentRegistry.live = nil
            host.stopFileWatching()
        }
        let spy = Spy()
        let engine = engine(spy, host: host)
        XCTAssertNotNil(host.server.replyDraft)
        engine.press()
        try await waitForIdle(engine)
        XCTAssertEqual(spy.reads, 1)
        XCTAssertEqual(spy.prompts.count, 1)
        XCTAssertTrue(spy.prompts[0].contains("Kannst du morgen die Folien schicken?"))
        XCTAssertEqual(spy.delivered.count, 1)
        XCTAssertEqual(spy.delivered.first?.0, "Ja, mache ich.")
        XCTAssertEqual(spy.delivered.first?.1, .wholeField)
        XCTAssertEqual(engine.status()["state"] as? String, "idle")
    }

    func testAnAppOnTheExcludedListIsNotReadAndTheOverlayGetsTheReason() async throws {
        let host = try makeHost()
        defer {
            AgentRegistry.live = nil
            host.stopFileWatching()
        }
        let spy = Spy()
        let bank = CaptureApp(bundleId: "com.1password.1password", name: "1Password", pid: 12)
        let engine = engine(spy, host: host, app: bank)
        engine.press()
        try await waitForIdle(engine)
        XCTAssertEqual(spy.reads, 0, "the window of a denied app is never read")
        XCTAssertTrue(spy.prompts.isEmpty)
        XCTAssertTrue(spy.delivered.isEmpty)
        let status = engine.status()
        XCTAssertEqual(status["state"] as? String, "message")
        // Screen capture is off here, as in the Swift app without a capture service, and the line is the Mac's own, word for word.
        XCTAssertNil(MacServerCapture.current?.service, "this test runs with screen capture off")
        XCTAssertEqual(status["message"] as? String, ReplyDraftSkip.denied(.deniedApp("com.1password.1password")).message)
        XCTAssertEqual(status["message"] as? String, "com.1password.1password is on the deny list, so ironpet did not read it.")
    }

    func testTheWorkingStateCarriesTheFieldFrameFromTheTopLeftOfTheScreen() async throws {
        let host = try makeHost()
        defer {
            AgentRegistry.live = nil
            host.stopFileWatching()
        }
        let spy = Spy()
        let engine = engine(spy, host: host)
        engine.controller?.loadPreview(.working, anchor: CGRect(x: 100, y: 100, width: 300, height: 40))
        let status = engine.status()
        XCTAssertEqual(status["state"] as? String, "working")
        let anchor = try XCTUnwrap(status["anchor"] as? [String: Double])
        XCTAssertEqual(anchor["x"], 100)
        XCTAssertEqual(anchor["width"], 300)
        XCTAssertEqual(anchor["height"], 40)
        if let primary = NSScreen.screens.first { XCTAssertEqual(anchor["y"], Double(primary.frame.height - 140)) }
        engine.cancel()
        XCTAssertEqual(engine.status()["state"] as? String, "idle")
    }
}
