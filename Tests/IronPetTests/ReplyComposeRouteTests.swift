import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer
@testable import IronPetHostKit

/// `POST /v1/reply-draft/compose` and its cancel and result routes: the window of a Windows desktop app in, a draft out, over a real
/// listener with a made-up agent. No real window, field, agent or data folder is touched.
@MainActor
final class ReplyComposeRouteTests: XCTestCase {
    private final class Spy {
        var prompts: [String] = []
        var runs: [ReplyRun] = []
        var drafts: [WrittenReplyDraft] = []
        var answer = "Ja, mache ich."
        var hang = false
        var started = 0
    }

    private var h: RemoteServerHarness!
    private var spy: Spy!
    private var composer: ReplyComposer!
    private let privacy = CapturePrivacy()
    private var far = ""
    private var phone = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]

    override func setUp() async throws {
        h = RemoteServerHarness()
        spy = Spy()
        let spy = spy!, privacy = privacy
        var deps = ReplyComposer.Dependencies()
        deps.privacy = { privacy }
        deps.tone = { "TONE \($0.promptId)" }
        deps.draft = { prompt in
            spy.prompts.append(prompt)
            spy.started += 1
            if spy.hang {
                // Cancelling the task ends the sleep, as it ends the agent's run.
                try? await Task.sleep(for: .seconds(30))
                return .failure(ReflectionError("cancelled"))
            }
            return .success(spy.answer)
        }
        deps.recordRun = { spy.runs.append($0) }
        deps.recordDraft = { spy.drafts.append($0) }
        composer = ReplyComposer(dependencies: deps)
        h.controller.server!.replyComposer = composer
        h.controller.server!.serveFront = true
        try await h.start()
        far = try await h.pairDevice(name: "Studio PC", extra: ["device_kind": "windows"], headers: network).token
        phone = try await h.pairDevice(name: "Test phone").token
    }

    override func tearDown() async throws { await h.stop() }

    // MARK: Fixtures

    private func node(_ role: String, _ value: String? = nil, focused: Bool = false, children: [[String: Any]] = []) -> [String: Any] {
        var object: [String: Any] = ["role": role, "children": children]
        if let value { object["value"] = value }
        if focused { object["focused"] = true }
        return object
    }

    /// A made-up chat window: a note outside the thread, then the thread with the message box focused.
    private func chatTree(box: [String: Any]? = nil) -> [String: Any] {
        node("Window", children: [
            node("Group", children: [node("StaticText", "Earlier note about the invoice")]),
            node("Group", children: [node("StaticText", "Ana"), node("StaticText", "Kannst du morgen die Folien schicken?"),
                                     box ?? node("TextArea", focused: true)]),
        ])
    }

    private func body(id: String = UUID().uuidString, app: String = "slack", name: String = "Slack", title: String = "Ana - Slack", url: String? = nil,
                      text: String = "", selection: String? = nil, tree: [String: Any]? = nil) -> [String: Any] {
        var field: [String: Any] = ["role": "TextArea", "label": "Message to Ana"]
        if !text.isEmpty { field["text"] = text }
        if let selection { field["selection"] = selection }
        var out: [String: Any] = ["id": id, "app_id": app, "app_name": name, "title": title, "field": field, "tree": tree ?? chatTree()]
        if let url { out["url"] = url }
        return out
    }

    private func compose(_ body: [String: Any], token: String? = nil, headers: [String: String]? = nil) async throws -> RemoteReply {
        try await h.request("POST", "/v1/reply-draft/compose", token: token ?? far, body: body, headers: headers ?? network)
    }

    private func message(_ reply: RemoteReply) -> String? { (reply.json["error"] as? [String: Any])?["message"] as? String }

    // MARK: Picture fallback

    func testAThinWindowIsReadFromThePictureLinesTheAppSentWithSecretsRedacted() async throws {
        let thin = node("Window", children: [node("StaticText", "Slack"), node("TextArea", focused: true)])
        var request = body(id: "picture-1", text: "my own typing", tree: thin)
        request["picture_lines"] = ["Ana", "Kannst du morgen die Folien schicken?", "my own typing", "key sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"]
        let reply = try await compose(request)
        XCTAssertEqual(reply.json["outcome"] as? String, "draft", String(decoding: reply.data, as: UTF8.self))
        let prompt = try XCTUnwrap(spy.prompts.last)
        XCTAssertTrue(prompt.contains("Kannst du morgen die Folien schicken?"))
        XCTAssertFalse(prompt.contains("my own typing\nkey"), "the field's own text is left out")
        XCTAssertFalse(prompt.contains("abcdefghijklmnopqrstuvwxyz0123456789"), "secrets in the picture are redacted")
    }

    func testAThinWindowWithoutPictureLinesOrWithNoMessagesInThePictureGivesNoConversation() async throws {
        let thin = node("Window", children: [node("TextArea", focused: true)])
        let without = try await compose(body(id: "picture-2", tree: thin))
        XCTAssertEqual(without.json["outcome"] as? String, "message")
        var empty = body(id: "picture-3", tree: thin)
        empty["picture_lines"] = [String]()
        let none = try await compose(empty)
        XCTAssertEqual(none.json["outcome"] as? String, "message")
        XCTAssertEqual(none.json["message"] as? String, ReplyDraftSkip.noConversation.message)
    }

    func testAWindowWithEnoughTextIgnoresPictureLines() async throws {
        let long = String(repeating: "Kannst du morgen die Folien schicken? ", count: 12)
        let full = node("Window", children: [node("StaticText", long), node("TextArea", focused: true)])
        var request = body(id: "picture-4", tree: full)
        request["picture_lines"] = ["A line from a picture that must not be used"]
        _ = try await compose(request)
        XCTAssertFalse(try XCTUnwrap(spy.prompts.last).contains("A line from a picture"))
    }

    // MARK: S1 and S2

    func testTheDraftComesBackCleanedWithTheConversationInThePrompt() async throws {
        spy.answer = "  Ja, mache ich.  "
        let id = "draft-1"
        let reply = try await compose(body(id: id))
        XCTAssertEqual(reply.status, 200, String(decoding: reply.data, as: UTF8.self))
        XCTAssertEqual(reply.json["outcome"] as? String, "draft")
        XCTAssertEqual(reply.json["text"] as? String, "Ja, mache ich.")
        XCTAssertEqual(reply.json["mode"] as? String, "reply")
        XCTAssertEqual(reply.json["id"] as? String, id)
        let prompt = try XCTUnwrap(spy.prompts.first)
        XCTAssertTrue(prompt.contains("Kannst du morgen die Folien schicken?"))
        XCTAssertTrue(prompt.contains(ReplyDraft.currentConversationMarker), "the thread is marked as the current conversation")
        XCTAssertTrue(prompt.contains("Earlier note about the invoice"))
        XCTAssertTrue(prompt.contains("Slack"), "the app is named")
        XCTAssertTrue(prompt.contains("Ana - Slack"), "the title is in the prompt")
        XCTAssertTrue(prompt.contains("Message to Ana"), "the field is described")
        // Nothing is recorded until the app says what it did with the draft.
        XCTAssertTrue(spy.runs.isEmpty)
        let done = try await h.request("POST", "/v1/reply-draft/compose/\(id)/result", token: far, body: ["state": "written"], headers: network)
        XCTAssertEqual(done.status, 200)
        XCTAssertEqual(spy.runs.count, 1)
        XCTAssertEqual(spy.runs.first?.outcome, .written)
        XCTAssertEqual(spy.runs.first?.draft, "Ja, mache ich.")
        XCTAssertEqual(spy.drafts.map(\.text), ["Ja, mache ich."])
        XCTAssertEqual(spy.drafts.first?.app.bundleId, "slack")
        XCTAssertEqual(spy.drafts.first?.title, "Ana - Slack")
        XCTAssertEqual(spy.drafts.first?.device, "Studio PC", "the draft names the computer it was written on, as capture labels it")
        let again = try await h.request("POST", "/v1/reply-draft/compose/\(id)/result", token: far, body: ["state": "written"], headers: network)
        XCTAssertEqual(again.status, 404, "a result counts once")
    }

    func testTheModeIsTheMacsForAnEmptyFieldAnInstructionAndASelection() async throws {
        let cases: [(text: String, selection: String?, mode: String)] = [
            ("", nil, "reply"),
            ("Say yes, tomorrow at ten", nil, "instruction"),
            ("Hello there world", "there", "rewrite"),
            ("   ", "   ", "reply"),
        ]
        for item in cases {
            let reply = try await compose(body(text: item.text, selection: item.selection))
            XCTAssertEqual(reply.json["mode"] as? String, item.mode, "\(item.text) / \(item.selection ?? "-")")
            let expected = ReplyDraft.mode(fieldText: item.text, selection: item.selection)
            XCTAssertEqual(ReplyComposer.name(of: expected), item.mode)
        }
        // An instruction and a rewrite put the field's text into the prompt, as the Mac does.
        let instruction = try XCTUnwrap(spy.prompts[1])
        XCTAssertTrue(instruction.contains("Say yes, tomorrow at ten"))
    }

    func testARewriteIsNotKeptAsTheSentDraft() async throws {
        let reply = try await compose(body(id: "rewrite-1", text: "Hello there world", selection: "there"))
        XCTAssertEqual(reply.json["mode"] as? String, "rewrite")
        _ = try await h.request("POST", "/v1/reply-draft/compose/rewrite-1/result", token: far, body: ["state": "written"], headers: network)
        XCTAssertEqual(spy.runs.first?.outcome, .written)
        XCTAssertTrue(spy.drafts.isEmpty, "a rewrite changes part of the field")
    }

    func testACopiedDraftIsKeptAsWrittenWithoutThePairingAndASkippedOneAsAnError() async throws {
        _ = try await compose(body(id: "copied-1"))
        let copied = try await h.request("POST", "/v1/reply-draft/compose/copied-1/result", token: far,
                                         body: ["state": "copied", "detail": "Copied to the clipboard."], headers: network)
        XCTAssertEqual(copied.status, 200)
        XCTAssertEqual(spy.runs.last?.outcome, .written)
        XCTAssertEqual(spy.runs.last?.detail, "Copied to the clipboard.")
        XCTAssertTrue(spy.drafts.isEmpty)
        _ = try await compose(body(id: "skipped-1"))
        _ = try await h.request("POST", "/v1/reply-draft/compose/skipped-1/result", token: far,
                                body: ["state": "skipped", "detail": "The field changed while ironpet was writing, so nothing was written."], headers: network)
        XCTAssertEqual(spy.runs.last?.outcome, .error)
        XCTAssertNil(spy.runs.last?.draft)
        XCTAssertEqual(spy.runs.last?.detail, "The field changed while ironpet was writing, so nothing was written.")
        let bad = try await h.request("POST", "/v1/reply-draft/compose/skipped-1/result", token: far, body: ["state": "whenever"], headers: network)
        XCTAssertEqual(bad.status, 404, "the first result used the id up")
    }

    func testTheNoReplyAnswerIsRecordedAndNothingIsToBeWritten() async throws {
        spy.answer = "NO_REPLY"
        let reply = try await compose(body())
        XCTAssertEqual(reply.json["outcome"] as? String, "no_reply")
        XCTAssertEqual(reply.json["message"] as? String, ReplyDraftSkip.noReplyNeeded.message)
        XCTAssertEqual(spy.runs.first?.outcome, .noReply)
    }

    func testAWindowWithoutTextAnswersWithTheMacsLine() async throws {
        let empty = node("Window", children: [node("Button", "Send"), node("TextArea", focused: true)])
        let reply = try await compose(body(tree: empty))
        XCTAssertEqual(reply.json["outcome"] as? String, "message")
        XCTAssertEqual(reply.json["message"] as? String, ReplyDraftSkip.noConversation.message)
        XCTAssertEqual(spy.started, 0)
    }

    func testAnAgentThatFailsGivesTheMessageAndAnErrorRun() async throws {
        let spy = spy!
        composer.dependencies.draft = { _ in
            spy.started += 1
            return .failure(ReflectionError("the agent is not installed"))
        }
        let reply = try await compose(body())
        XCTAssertEqual(reply.json["outcome"] as? String, "message")
        XCTAssertEqual(reply.json["message"] as? String, "No draft: the agent is not installed")
        XCTAssertEqual(spy.runs.first?.outcome, .error)
    }

    // MARK: S3

    func testCancelEndsTheRunningDraftAndNothingIsRecorded() async throws {
        spy.hang = true
        let pending = Task { try await compose(body(id: "slow-1")) }
        for _ in 0..<200 where spy.started == 0 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(spy.started, 1, "the agent was asked")
        let cancel = try await h.request("POST", "/v1/reply-draft/compose/slow-1/cancel", token: far, headers: network)
        XCTAssertEqual(cancel.status, 200)
        XCTAssertEqual(cancel.json["cancelled"] as? Bool, true)
        let reply = try await pending.value
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["outcome"] as? String, "cancelled")
        XCTAssertNil(reply.json["text"], "no draft is handed out after a cancel")
        XCTAssertTrue(spy.runs.isEmpty, "a cancelled run is not recorded")
        XCTAssertTrue(spy.drafts.isEmpty)
        let late = try await h.request("POST", "/v1/reply-draft/compose/slow-1/result", token: far, body: ["state": "written"], headers: network)
        XCTAssertEqual(late.status, 404)
        let again = try await h.request("POST", "/v1/reply-draft/compose/slow-1/cancel", token: far, headers: network)
        XCTAssertEqual(again.json["cancelled"] as? Bool, false, "a second cancel finds nothing")
    }

    func testANewPressCancelsTheOldDraftOfTheSameComputer() async throws {
        spy.hang = true
        let first = Task { try await compose(body(id: "first")) }
        for _ in 0..<200 where spy.started == 0 { try await Task.sleep(for: .milliseconds(25)) }
        spy.hang = false
        let second = try await compose(body(id: "second"))
        XCTAssertEqual(second.json["outcome"] as? String, "draft")
        let reply = try await first.value
        XCTAssertEqual(reply.json["outcome"] as? String, "cancelled")
    }

    func testAnotherDeviceCannotCancelOrFinishMyDraft() async throws {
        _ = try await compose(body(id: "mine"))
        let other = try await h.pairDevice(name: "Laptop", extra: ["device_kind": "windows"], headers: network).token
        let cancel = try await h.request("POST", "/v1/reply-draft/compose/mine/cancel", token: other, headers: network)
        XCTAssertEqual(cancel.json["cancelled"] as? Bool, false)
        let result = try await h.request("POST", "/v1/reply-draft/compose/mine/result", token: other, body: ["state": "written"], headers: network)
        XCTAssertEqual(result.status, 404)
        XCTAssertTrue(spy.runs.isEmpty)
    }

    // MARK: S4

    func testEmailAndChatWindowsGetTheirOwnTone() async throws {
        _ = try await compose(body(app: "OUTLOOK", name: "Outlook", title: "Re: Offer - Outlook"))
        _ = try await compose(body(app: "slack", name: "Slack"))
        _ = try await compose(body(app: "ms-teams", name: "Teams", title: "Ana | Microsoft Teams"))
        _ = try await compose(body(app: "msedge", name: "msedge", title: "Inbox - Mail", url: "https://mail.google.com/mail/u/0/#inbox",
                                   tree: ["role": "Window", "children": [["role": "WebArea", "url": "https://mail.google.com/mail/u/0/#inbox", "children": chatTree()["children"] as Any]]]))
        XCTAssertTrue(spy.prompts[0].contains("How to write this reply:\nTONE reply-tone-email"))
        XCTAssertTrue(spy.prompts[1].contains("How to write this reply:\nTONE reply-tone-slack"))
        XCTAssertTrue(spy.prompts[2].contains("How to write this reply:\nTONE reply-tone-slack"))
        XCTAssertTrue(spy.prompts[3].contains("How to write this reply:\nTONE reply-tone-email"), "the address of a web mail window names the kind")
    }

    // MARK: S5

    func testThePasswordManagerAPrivateWindowAndANeverCaptureAppAreRefusedBeforeTheAgent() async throws {
        privacy.setExcluded(["Vault Notes"])
        let manager = try await compose(body(app: "1Password", name: "1Password", title: "Vault"))
        XCTAssertEqual(manager.status, 403)
        XCTAssertEqual((manager.json["error"] as? [String: Any])?["code"] as? String, "denied")
        XCTAssertEqual(message(manager), "1Password is on the deny list, so ironpet did not read it.")
        let keepass = try await compose(body(app: "KeePassXC", name: "KeePassXC", title: "Database"))
        XCTAssertEqual(keepass.status, 403)
        let excluded = try await compose(body(app: "VaultNotes", name: "Vault Notes", title: "Notes"))
        XCTAssertEqual(excluded.status, 403, "the server's Never capture list applies by app name")
        for (browser, title) in [("msedge", "InPrivate - Microsoft Edge"), ("firefox", "News - Mozilla Firefox Private Browsing"),
                                 ("chrome", "Shop - Google Chrome (Incognito)")] {
            let reply = try await compose(body(app: browser, name: browser, title: title, url: "https://example.com"))
            XCTAssertEqual(reply.status, 403, browser)
            XCTAssertEqual(message(reply), ReplyDraftSkip.denied(.privateWindow).message, browser)
        }
        let host = try await compose(body(app: "chrome", name: "chrome", title: "Vault", url: "https://my.bitwarden.com/vault"))
        XCTAssertEqual(host.status, 403)
        let noAddress = try await compose(body(app: "chrome", name: "chrome", title: "Docs - Google Chrome"))
        XCTAssertEqual(noAddress.status, 403, "a browser window with no address fails closed")
        XCTAssertEqual(spy.started, 0, "the agent saw none of them")
        XCTAssertTrue(spy.prompts.isEmpty)
    }

    func testAFocusedPasswordFieldIsRefused() async throws {
        let tree = chatTree(box: node("SecureTextField", focused: true))
        let reply = try await compose(body(tree: tree))
        XCTAssertEqual(reply.status, 403)
        XCTAssertEqual(message(reply), ReplyDraftSkip.secureField.message)
        XCTAssertEqual(spy.started, 0)
    }

    func testPausedCaptureIsRefusedLikeOnTheMac() async throws {
        privacy.pause(for: 60)
        let reply = try await compose(body())
        XCTAssertEqual(reply.status, 403)
        XCTAssertEqual(message(reply), ReplyDraftSkip.denied(.paused).message)
    }

    // MARK: The gate

    func testAPhoneIsRefusedAndNoTokenIsUnauthorized() async throws {
        let refused = try await compose(body(), token: phone, headers: [:])
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual((refused.json["error"] as? [String: Any])?["code"] as? String, "desktop_only")
        let cancel = try await h.request("POST", "/v1/reply-draft/compose/x/cancel", token: phone)
        XCTAssertEqual(cancel.status, 403)
        let result = try await h.request("POST", "/v1/reply-draft/compose/x/result", token: phone, body: ["state": "written"])
        XCTAssertEqual(result.status, 403)
        let nobody = try await h.request("POST", "/v1/reply-draft/compose", token: nil, body: body())
        XCTAssertEqual(nobody.status, 401)
        XCTAssertEqual(spy.started, 0)
    }

    func testABadBodyIsRefused() async throws {
        var noTree = body()
        noTree["tree"] = nil
        let missing = try await compose(noTree)
        XCTAssertEqual(missing.status, 400)
        var noID = body()
        noID["id"] = nil
        let noId = try await compose(noID)
        XCTAssertEqual(noId.status, 400)
        var noApp = body()
        noApp["app_id"] = nil
        let app = try await compose(noApp)
        XCTAssertEqual(app.status, 400)
    }

    func testAHugeTreeIsCutToTheReadBudget() throws {
        let many = (0..<(ReplyComposer.maxNodes + 500)).map { node("StaticText", "line \($0)") }
        let input = try ReplyComposer.input(from: body(tree: node("Window", children: many)))
        XCTAssertEqual(input.root.children.count, ReplyComposer.maxNodes - 1, "the budget counts the window itself")
        var deep: [String: Any] = node("StaticText", "bottom")
        for _ in 0..<(ReplyComposer.maxDepth + 40) { deep = node("Group", children: [deep]) }
        let nested = try ReplyComposer.input(from: body(tree: deep))
        var depth = 0
        var current: AXNode? = nested.root
        while let next = current?.children.first { depth += 1; current = next }
        XCTAssertLessThanOrEqual(depth, ReplyComposer.maxDepth)
    }
}
