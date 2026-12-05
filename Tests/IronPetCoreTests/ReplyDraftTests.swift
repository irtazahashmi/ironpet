import XCTest
@testable import IronPetCore

final class ReplyDraftTests: XCTestCase {
    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack", pid: 1)

    private func read(_ messages: [String], draft: String = "", app: CaptureApp? = nil, title: String? = "Ana") -> WindowRead {
        WindowRead(app: app ?? slack, title: title, url: "https://app.slack.com/client/T1/C1",
                   root: CaptureFixtures.slack(messages: messages, draft: draft))
    }

    // MARK: Pipeline

    func testTheConversationIsTheMessagesWithoutControlsAndWithoutTheTypedDraft() throws {
        let window = read(["Can you review PR 4649?", "The deploy waits for it."], draft: "On it")
        let text = try XCTUnwrap(ReplyDraft.conversation(in: window))
        XCTAssertTrue(text.hasSuffix("The deploy waits for it."), "the last message ends the conversation")
        XCTAssertFalse(text.contains("On it"), "a half-written reply is not part of the conversation")
        for label in ["Bold: off", "Send now", "Message to Ana"] { XCTAssertFalse(text.contains(label), label) }
    }

    func testAWindowWithNoTextHasNoConversation() {
        let window = WindowRead(app: slack, title: nil, url: nil, root: AXNode(role: "Window", children: [AXNode(role: "Button", title: "Send")]))
        XCTAssertNil(ReplyDraft.conversation(in: window))
    }

    func testALongConversationKeepsTheNewestLines() throws {
        let messages = (1...1_500).map { "message number \($0) with some filler words to take up room" }
        let text = try XCTUnwrap(ReplyDraft.conversation(in: read(messages)))
        XCTAssertLessThanOrEqual(text.count, ReplyDraft.maxConversationCharacters + 100)
        XCTAssertTrue(text.contains("message number 1500"))
        XCTAssertFalse(text.contains("message number 1 "))
    }

    func testThePromptCarriesTheConversationTheLanguageRuleAndTheContext() {
        let prompt = ReplyDraft.prompt(conversation: "Ana\nKannst du das Deployment prüfen?", appName: "Slack", windowTitle: "Ana",
                                       context: "About the user:\nWrites short, friendly messages.", mode: .instruction("Klar"), petName: "Ghost")
        XCTAssertTrue(prompt.contains("Kannst du das Deployment prüfen?"))
        XCTAssertTrue(prompt.contains("Write in the same language as the conversation"))
        XCTAssertTrue(prompt.contains("Writes short, friendly messages."))
        XCTAssertTrue(prompt.contains("Slack (Ana)"))
        XCTAssertTrue(prompt.contains("<instruction>\nKlar\n</instruction>"), "S2: the typed text is an instruction")
    }

    func testTheModeFollowsTheFieldAndTheSelection() {
        XCTAssertEqual(ReplyDraft.mode(fieldText: nil, selection: nil), .reply, "S1: no text")
        XCTAssertEqual(ReplyDraft.mode(fieldText: "  \n", selection: ""), .reply, "S1: only whitespace")
        XCTAssertEqual(ReplyDraft.mode(fieldText: " tell him yes ", selection: nil), .instruction("tell him yes"), "S2")
        XCTAssertEqual(ReplyDraft.mode(fieldText: "One. Two.", selection: "Two."), .rewrite(selection: "Two.", field: "One. Two."), "S3")
        XCTAssertEqual(ReplyDraft.mode(fieldText: "One. Two.", selection: " "), .instruction("One. Two."), "a blank selection is no selection")
        XCTAssertTrue(ReplyDraft.mode(fieldText: "a", selection: "a").replacesSelection)
        XCTAssertFalse(ReplyDraft.Mode.reply.replacesSelection)
        XCTAssertFalse(ReplyDraft.Mode.instruction("x").replacesSelection)
    }

    func testARewritePromptNamesTheSelectionAndKeepsTheFieldAsContext() {
        let prompt = ReplyDraft.prompt(conversation: "Ana\nOK?", appName: "Slack", windowTitle: nil, context: "",
                                       mode: .rewrite(selection: "Two.", field: "One. Two. Three."), petName: "Ghost")
        XCTAssertTrue(prompt.contains("<selection>\nTwo.\n</selection>"))
        XCTAssertTrue(prompt.contains("<field>\nOne. Two. Three.\n</field>"))
        XCTAssertTrue(prompt.contains("Rewrite only"))
        XCTAssertFalse(prompt.contains("<instruction>"))
    }

    func testThePromptCarriesTheToneOfTheChosenKind() {
        let prompt = ReplyDraft.prompt(conversation: "hi", appName: "Slack", windowTitle: nil, context: "", petName: "Ghost",
                                       tone: "Short and to the point.")
        XCTAssertTrue(prompt.contains("How to write this reply:\nShort and to the point."))
        let bare = ReplyDraft.prompt(conversation: "hi", appName: "Slack", windowTitle: nil, context: "", petName: "Ghost", tone: "  ")
        XCTAssertFalse(bare.contains("How to write this reply"), "an empty tone adds no section")
    }

    func testEachKindHasItsOwnTonePromptInSettings() {
        XCTAssertEqual(ReplyKind.allCases.map(\.promptId), ["reply-tone-standard", "reply-tone-slack", "reply-tone-email", "reply-tone-document"])
        for kind in ReplyKind.allCases {
            XCTAssertNotNil(Prompts.info(kind.promptId), "\(kind) is on the Prompts page")
            XCTAssertFalse(Prompts.defaultText(kind.promptId)?.isEmpty ?? true, "\(kind) has a default tone")
        }
        XCTAssertEqual(ReplyKind.allCases.map(\.label), ["Other", "Chat", "Email", "Document"])
    }

    // MARK: Kind detection

    private func kind(_ bundle: String, title: String? = nil, url: String? = nil, selection: String? = nil) -> ReplyKind {
        ReplyKind.detect(bundleId: bundle, title: title, url: url, selection: selection)
    }

    func testMailAppsAndWebmailAreEmail() {
        XCTAssertEqual(kind("com.apple.mail"), .email)
        XCTAssertEqual(kind("com.microsoft.Outlook"), .email)
        XCTAssertEqual(kind("com.apple.Safari", title: "Re: Offer", url: "https://mail.google.com/mail/u/0/#inbox"), .email)
        XCTAssertEqual(kind("com.google.Chrome", url: "https://outlook.office.com/mail/inbox"), .email)
        XCTAssertEqual(kind("com.google.Chrome", title: "Inbox (3) - Gmail", url: nil), .email)
    }

    func testChatAppsAndTheirWebAddressesAreChat() {
        for bundle in ["com.tinyspeck.slackmacgap", "com.microsoft.teams2", "ru.keepcoder.Telegram", "net.whatsapp.WhatsApp", "com.apple.MobileSMS"] {
            XCTAssertEqual(kind(bundle), .chat, bundle)
        }
        XCTAssertEqual(kind("com.apple.Safari", url: "https://app.slack.com/client/T1/C1"), .chat)
        XCTAssertEqual(kind("com.apple.Safari", url: "https://web.whatsapp.com/"), .chat)
        XCTAssertEqual(kind("com.apple.Safari", url: "https://teams.microsoft.com/v2/"), .chat)
    }

    func testDocumentEditorsAndLongSelectionsAreDocument() {
        XCTAssertEqual(kind("com.apple.Pages"), .document)
        XCTAssertEqual(kind("com.microsoft.Word"), .document)
        XCTAssertEqual(kind("notion.id"), .document)
        XCTAssertEqual(kind("com.google.Chrome", url: "https://docs.google.com/document/d/1/edit"), .document)
        XCTAssertEqual(kind("com.google.Chrome", url: "https://www.notion.so/page"), .document)
        XCTAssertEqual(kind("com.example.Editor", selection: String(repeating: "word ", count: 60)), .document)
    }

    func testAnythingElseIsOther() {
        XCTAssertEqual(kind("com.example.Editor"), .other)
        XCTAssertEqual(kind("com.google.Chrome", title: "Weather", url: "https://example.com/"), .other)
        XCTAssertEqual(kind("com.example.Editor", selection: "short"), .other)
        XCTAssertEqual(kind("com.google.Chrome", title: "Inbox - Linear", url: "https://linear.app/x"), .other)
        XCTAssertEqual(kind("com.apple.Safari", url: "https://www.icloud.com/mail/"), .other, "iCloud hosts mail as well as documents")
    }

    func testTheAppBeatsTheSelection() {
        XCTAssertEqual(kind("com.tinyspeck.slackmacgap", selection: String(repeating: "word ", count: 60)), .chat)
    }

    func testTheDocumentPromptRewritesInsteadOfAnswering() {
        let prompt = ReplyDraft.prompt(conversation: "A paragraph.", appName: "Pages", windowTitle: nil, context: "", petName: "Ghost",
                                       tone: Prompts.defaultText(ReplyKind.document.promptId) ?? "", kind: .document)
        XCTAssertTrue(prompt.contains("Rewrite the text the user selected, or continue"))
        XCTAssertFalse(prompt.contains("last message"), "a document is not a message to answer")
        let mail = ReplyDraft.prompt(conversation: "hi", appName: "Mail", windowTitle: nil, context: "", petName: "Ghost",
                                     tone: Prompts.defaultText(ReplyKind.email.promptId) ?? "", kind: .email)
        XCTAssertTrue(mail.contains("greeting in the style of the thread"))
        XCTAssertTrue(mail.contains("sign-off in the style of the thread"))
    }

    func testThePromptLeavesOutEmptyContextAndAnEmptyField() {
        let prompt = ReplyDraft.prompt(conversation: "hi", appName: "Mail", windowTitle: nil, context: "  ", petName: "Ghost")
        XCTAssertFalse(prompt.contains("What you know about the user"))
        XCTAssertFalse(prompt.contains("<instruction>"))
    }

    func testTheAnswerLosesFencesLabelsAndQuotes() {
        XCTAssertEqual(ReplyDraft.cleaned("```\nSounds good.\n```"), "Sounds good.")
        XCTAssertEqual(ReplyDraft.cleaned("Reply: Sounds good."), "Sounds good.")
        XCTAssertEqual(ReplyDraft.cleaned("\"Sounds good.\""), "Sounds good.")
        XCTAssertEqual(ReplyDraft.cleaned("  Sounds \"good\".  "), "Sounds \"good\".")
    }

    // MARK: Context

    func testNamesAreCapitalisedWordsThatRepeat() {
        let text = "Ana: Is Berlin ready?\nme: Ask Ana about Berlin\nAna: Berlin is fine"
        XCTAssertEqual(ReplyDraft.names(in: text), ["Ana", "Berlin"], "equal counts sort by name")
        XCTAssertEqual(ReplyDraft.names(in: "Ana\nCan you review it?\nAna\nThanks"), ["Ana"], "an author line on its own is a name")
        XCTAssertEqual(ReplyDraft.names(in: "Hello there\nHello again"), [], "a word that only starts a line is not a name")
    }

    func testTheContextBlockSkipsEmptyParts() {
        XCTAssertEqual(ReplyDraft.contextBlock(me: "", people: "", tasks: [], screen: []), "")
        let block = ReplyDraft.contextBlock(me: "Likes short replies", people: "", tasks: ["Send Ana the invoice"], screen: [])
        XCTAssertTrue(block.contains("About the user:\nLikes short replies"))
        XCTAssertTrue(block.contains("- Send Ana the invoice"))
        XCTAssertFalse(block.contains("people"))
    }

    // MARK: Privacy

    func testASecureFieldStopsTheReadBeforeAnythingIsRead() {
        let skip = ReplyDraft.checkBeforeReading(app: slack, focusIsSecure: true, privacy: CapturePrivacy())
        XCTAssertEqual(skip, .secureField)
        XCTAssertTrue(skip?.message.contains("password") == true)
    }

    func testTheHardFloorAndTheUsersDenyListStopTheRead() {
        let privacy = CapturePrivacy()
        privacy.setExcluded(["com.tinyspeck.slackmacgap"])
        XCTAssertEqual(ReplyDraft.checkBeforeReading(app: slack, focusIsSecure: false, privacy: privacy), .denied(.deniedApp("com.tinyspeck.slackmacgap")))
        let vault = CaptureApp(bundleId: "com.1password.1password", name: "1Password", pid: 2)
        XCTAssertEqual(ReplyDraft.checkBeforeReading(app: vault, focusIsSecure: false, privacy: CapturePrivacy()), .denied(.deniedApp("com.1password.1password")))
        XCTAssertTrue(ReplyDraft.checkBeforeReading(app: vault, focusIsSecure: false, privacy: CapturePrivacy())?.message.contains("deny list") == true)
    }

    func testPauseAndTheLockScreenStopTheRead() {
        let privacy = CapturePrivacy()
        privacy.pause(for: 600)
        XCTAssertEqual(ReplyDraft.checkBeforeReading(app: slack, focusIsSecure: false, privacy: privacy), .denied(.paused))
        privacy.resume()
        privacy.setScreenLocked(true)
        XCTAssertEqual(ReplyDraft.checkBeforeReading(app: slack, focusIsSecure: false, privacy: privacy), .denied(.locked))
    }

    func testAnOrdinaryAppIsReadWithCaptureSwitchedOff() {
        XCTAssertNil(ReplyDraft.checkBeforeReading(app: slack, focusIsSecure: false, privacy: CapturePrivacy()))
    }

    func testAPrivateBrowserWindowAndADeniedHostAreRefusedAfterTheRead() {
        let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari", pid: 3)
        let privateWindow = WindowRead(app: safari, title: "Private Browsing", url: "https://example.com/", root: AXNode(role: "Window"))
        XCTAssertEqual(ReplyDraft.checkAfterReading(privateWindow, privacy: CapturePrivacy()), .denied(.privateWindow))
        let bank = WindowRead(app: safari, title: "Vault", url: "https://my.1password.com/", root: AXNode(role: "Window"))
        XCTAssertEqual(ReplyDraft.checkAfterReading(bank, privacy: CapturePrivacy()), .denied(.deniedHost("my.1password.com")))
        let localInBrowser = WindowRead(app: safari, title: "secret.txt", url: "file:///Users/me/secret.txt", root: AXNode(role: "Window"))
        XCTAssertEqual(ReplyDraft.checkAfterReading(localInBrowser, privacy: CapturePrivacy()), .denied(.unsafeURL))
    }

    func testNonBrowserElectronWebViewsAreAllowedUnlessOnADeniedHost() {
        let cursor = CaptureApp(bundleId: "com.todesktop.230313mzl4w4u92", name: "Cursor", pid: 4)
        let fileURL = WindowRead(app: cursor, title: "ironpet", url: "file:///Applications/Cursor.app/index.html", root: AXNode(role: "Window"))
        XCTAssertNil(ReplyDraft.checkAfterReading(fileURL, privacy: CapturePrivacy()))
        let blankURL = WindowRead(app: cursor, title: "ironpet", url: "about:blank", root: AXNode(role: "Window"))
        XCTAssertNil(ReplyDraft.checkAfterReading(blankURL, privacy: CapturePrivacy()))
        let deniedHost = WindowRead(app: cursor, title: "Vault", url: "https://vault.bitwarden.com/", root: AXNode(role: "Window"))
        XCTAssertEqual(ReplyDraft.checkAfterReading(deniedHost, privacy: CapturePrivacy()), .denied(.deniedHost("vault.bitwarden.com")))
    }

    // MARK: Config

    func testTheReplyHotkeyDefaultsOnAndCanBeCleared() throws {
        XCTAssertEqual(Config().hotkeys.replyDraft, "ctrl+opt+r")
        let defaults = Config.Hotkeys()
        let others = [defaults.chat, defaults.captureWindow, defaults.captureRegion, defaults.voice, defaults.voiceMode, defaults.dictation]
        XCTAssertFalse(others.contains(defaults.replyDraft), "the default does not clash with another default shortcut")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        try #"{"hotkeys":{"chat":"cmd+opt+h"}}"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load(from: file).config.hotkeys.replyDraft, "ctrl+opt+r", "an older config gets the default")
        try #"{"hotkeys":{"replyDraft":"cmd+opt+r"}}"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load(from: file).config.hotkeys.replyDraft, "cmd+opt+r")
        try #"{"hotkeys":{"replyDraft":""}}"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load(from: file).config.hotkeys.replyDraft, "", "an empty shortcut stays off")
    }

    func testThinTextIsBelowTheThreshold() {
        XCTAssertTrue(ReplyDraft.isThin(nil))
        XCTAssertTrue(ReplyDraft.isThin("Rakuten Viber\nSearch"))
        XCTAssertFalse(ReplyDraft.isThin(String(repeating: "a", count: ReplyDraft.minimumConversationCharacters)))
    }

    func testOCRConversationDropsTheFieldTextAndRedactsSecrets() {
        let text = ReplyDraft.conversation(fromOCR: ["Ana", "Hallo, token ghp_abcdefghijklmnopqrstuvwxyz0123456789", "half written reply"], excluding: ["half written reply"])
        XCTAssertNotNil(text)
        XCTAssertFalse(text?.contains("half written reply") == true)
        XCTAssertFalse(text?.contains("ghp_abcdefghijklmnopqrstuvwxyz0123456789") == true)
        XCTAssertNil(ReplyDraft.conversation(fromOCR: [], excluding: []))
    }

    func testTheNoReplyMarkerIsDetectedOnlyAsTheWholeAnswer() {
        XCTAssertTrue(ReplyDraft.isNoReply("NO_REPLY"))
        XCTAssertTrue(ReplyDraft.isNoReply("  NO_REPLY\n"))
        XCTAssertFalse(ReplyDraft.isNoReply("The window has no messages."))
        XCTAssertTrue(ReplyDraft.prompt(conversation: "x", appName: "A", windowTitle: nil, context: "", petName: "Ghost").contains("NO_REPLY"))
    }
}
