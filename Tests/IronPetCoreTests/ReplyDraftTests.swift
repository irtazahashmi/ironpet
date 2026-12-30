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

    // MARK: Conversation filtering (#643)

    private let browser = CaptureApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 2)

    private func text(_ value: String) -> AXNode { AXNode(role: "StaticText", value: value) }

    /// A web mail thread with made-up names: navigation, banner and complementary landmarks, a thread, and a compose box whose focused
    /// body sits next to an address field, an autocomplete list, a status line and a live region.
    private func mailWindow(thread: [String], outside: [String] = []) -> WindowRead {
        let nav = AXNode(role: "Group", subrole: "LandmarkNavigation", children: ["Inbox", "Starred", "Project Falcon"].map(text))
        let banner = AXNode(role: "Group", subrole: "LandmarkBanner", children: [text("Search mail")])
        let aside = AXNode(role: "Group", subrole: "LandmarkComplementary", children: [text("Calendar side panel")])
        let compose = AXNode(role: "Group", children: [
            AXNode(role: "ComboBox", value: "carla@example.test", description: "Recipients"),
            AXNode(role: "ListBox", children: [text("dave@example.test"), text("dana@example.test")]),
            AXNode(role: "Group", subrole: "ApplicationStatus", children: [text("Attachment preview ready")]),
            AXNode(role: "Group", ariaLive: "polite", children: [text("1 suggestion available")]),
            AXNode(role: "TextArea", focused: true),
        ])
        let threadNode = AXNode(role: "Group", children: thread.map(text) + [compose])
        let web = AXNode(role: "WebArea", url: "https://mail.example.test/thread/1", children: [nav, banner, aside] + outside.map(text) + [threadNode])
        return WindowRead(app: browser, title: "Thread", url: "https://mail.example.test/thread/1", root: AXNode(role: "Window", children: [web]))
    }

    func testLiveRegionsAndSuggestionListsAreNotTheConversation() throws {
        let text = try XCTUnwrap(ReplyDraft.conversation(in: mailWindow(thread: ["Carla Sample", "Can you send the invoice again?"])))
        for noise in ["Attachment preview ready", "1 suggestion available", "dave@example.test", "dana@example.test", "carla@example.test"] {
            XCTAssertFalse(text.contains(noise), "S1: \(noise)")
        }
        XCTAssertTrue(text.hasSuffix("Can you send the invoice again?"), "S1")
    }

    func testNavigationBannerAndComplementaryLandmarksAreNotInTheText() throws {
        let window = mailWindow(thread: ["Carla Sample", "Hello."])
        let text = try XCTUnwrap(ReplyDraft.conversation(in: window))
        for label in ["Inbox", "Starred", "Project Falcon", "Search mail", "Calendar side panel"] { XCTAssertFalse(text.contains(label), "S2: \(label)") }
        let prompt = ReplyDraft.prompt(conversation: text, appName: "Chrome", windowTitle: window.title, context: "", petName: "Ghost", kind: .email)
        for label in ["Inbox", "Search mail", "Calendar side panel"] { XCTAssertFalse(prompt.contains(label), "S2: \(label)") }
    }

    func testTextOutsideTheConversationAreaIsContextBeforeTheMarkedCurrentConversation() throws {
        let text = try XCTUnwrap(ReplyDraft.conversation(in: mailWindow(thread: ["Carla Sample", "Hello."], outside: ["Earlier note about the invoice"])))
        let lines = text.components(separatedBy: "\n")
        let marker = try XCTUnwrap(lines.firstIndex(of: ReplyDraft.currentConversationMarker), "S3")
        XCTAssertEqual(lines[..<marker].filter { !$0.isEmpty }, ["Earlier note about the invoice"], "S3")
        XCTAssertEqual(Array(lines[(marker + 1)...]), ["Carla Sample", "Hello."], "S3")
    }

    func testAWindowWithoutAFocusedFieldIsReadWholeWithoutAMarker() throws {
        let web = AXNode(role: "WebArea", children: [text("One"), AXNode(role: "Group", subrole: "LandmarkNavigation", children: [text("Menu")]), text("Two")])
        let window = WindowRead(app: browser, title: nil, url: nil, root: AXNode(role: "Window", children: [web]))
        XCTAssertEqual(ReplyDraft.conversation(in: window), "One\nTwo")
    }

    func testChatAndNativeMailKeepThePersonsLastMessageAndDropNavigation() throws {
        let chat = WindowRead(app: slack, title: "Ana", url: nil, root: AXNode(role: "Window", children: [
            AXNode(role: "Group", subrole: "LandmarkNavigation", children: [text("Channels")]),
            AXNode(role: "Group", children: [text("Ana"), text("Lunch at noon?"), AXNode(role: "TextArea", focused: true)]),
        ]))
        XCTAssertEqual(ReplyDraft.conversation(in: chat), "Ana\nLunch at noon?", "S6")
        let mail = CaptureApp(bundleId: "com.apple.mail", name: "Mail", pid: 3)
        let native = WindowRead(app: mail, title: "Re: Plans", url: nil, root: AXNode(role: "Window", children: [
            AXNode(role: "Outline", children: [text("Mailboxes"), text("Drafts")]),
            AXNode(role: "Group", children: [text("Bo Example"), text("Can we move the call?"), AXNode(role: "TextArea", focused: true)]),
        ]))
        let result = try XCTUnwrap(ReplyDraft.conversation(in: native))
        XCTAssertTrue(result.hasSuffix("Can we move the call?"), "S6")
        XCTAssertTrue(result.contains(ReplyDraft.currentConversationMarker), "S6")
    }

    // MARK: Expanding (#643)

    private final class FakeDisclosure: Expandable {
        let log: Log
        let name: String
        let opens: Bool
        init(_ name: String, log: Log, opens: Bool = true) { self.name = name; self.log = log; self.opens = opens }
        func expand() -> Bool { log.events.append("expand \(name)"); return opens }
        func collapse() { log.events.append("collapse \(name)") }
    }

    private final class Log { var events: [String] = [] }

    func testOnlyCollapsedDisclosuresInTheConversationAreCandidates() {
        let outside = AXNode(role: "Group", children: [AXNode(role: "DisclosureTriangle", expanded: false)])
        let area = AXNode(role: "Group", children: [
            AXNode(role: "Group", subrole: "Summary", expanded: false), AXNode(role: "Button", title: "Reply"), AXNode(role: "Group", subrole: "Summary", expanded: true),
            AXNode(role: "DisclosureTriangle", value: "0"), AXNode(role: "DisclosureTriangle", value: "1"), text("Hello."),
            AXNode(role: "TextArea", focused: true),
        ])
        let root = AXNode(role: "Window", children: [outside, area])
        // Pre-order: 0 window, 1 outside, 2 its child, 3 area, 4 collapsed summary, 5 button, 6 open summary, 7 closed triangle.
        XCTAssertEqual(ReplyDraft.expandCandidates(in: root), [4, 7], "S4")
    }

    func testExpandedElementsAreCollapsedAgainAndOnlyThose() {
        let log = Log()
        let items: [any Expandable] = [FakeDisclosure("a", log: log), FakeDisclosure("b", log: log, opens: false), FakeDisclosure("c", log: log)]
        let value = ThreadExpansion.withExpanded(items, settle: { _ in log.events.append("settle") }, read: { log.events.append("read"); return 7 })
        XCTAssertEqual(value, 7)
        XCTAssertEqual(log.events, ["expand a", "expand b", "expand c", "settle", "read", "collapse c", "collapse a"], "S4")
    }

    func testTheExpandCapHoldsAndTheTimeLimitStopsExpanding() {
        let log = Log()
        let many: [any Expandable] = (0..<30).map { FakeDisclosure("\($0)", log: log) }
        _ = ThreadExpansion.withExpanded(many, settle: { _ in }, read: {})
        XCTAssertEqual(log.events.filter { $0.hasPrefix("expand") }.count, ThreadExpansion.maxElements, "S4")
        XCTAssertEqual(log.events.filter { $0.hasPrefix("collapse") }.count, ThreadExpansion.maxElements, "S4")

        let slowLog = Log()
        var clock: TimeInterval = 0
        let slow: [any Expandable] = (0..<5).map { FakeDisclosure("\($0)", log: slowLog) }
        _ = ThreadExpansion.withExpanded(slow, now: { clock += 0.6; return clock }, settle: { _ in }, read: {})
        XCTAssertEqual(slowLog.events.filter { $0.hasPrefix("expand") }.count, 1, "S4: the second check is past one second")
        XCTAssertEqual(slowLog.events.filter { $0.hasPrefix("collapse") }.count, 1, "S4")
    }

    func testTheNoReplyMarkerIsRecognisedAndAskedFor() {
        XCTAssertTrue(ReplyDraft.isNoReply("NO_REPLY"), "S5")
        XCTAssertTrue(ReplyDraft.isNoReply("```\nNO_REPLY.\n```"), "S5")
        XCTAssertFalse(ReplyDraft.isNoReply("Thanks, I will look."), "S5")
        XCTAssertEqual(ReplyDraftSkip.noReplyNeeded.message, "Nothing to fill in here", "S5")
        let prompt = ReplyDraft.prompt(conversation: "Hi", appName: "Chrome", windowTitle: nil, context: "", petName: "Ghost", kind: .email)
        XCTAssertTrue(prompt.contains("answer with exactly NO_REPLY"), "S5")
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

    /// S4: on Windows the id is the process name without `.exe`, in the case the system gives it.
    func testWindowsProcessNamesGiveTheSameKindsAsTheMacsBundleIds() {
        for name in ["OUTLOOK", "olk", "Thunderbird"] { XCTAssertEqual(kind(name), .email, name) }
        for name in ["slack", "ms-teams", "Teams", "Telegram", "WhatsApp", "Discord", "Signal"] { XCTAssertEqual(kind(name), .chat, name) }
        for name in ["WINWORD", "Notion", "Obsidian", "notepad"] { XCTAssertEqual(kind(name), .document, name) }
        XCTAssertEqual(kind("msedge", url: "https://mail.google.com/mail/u/0/#inbox"), .email)
        XCTAssertEqual(kind("chrome", title: "Inbox (3) - Gmail - Google Chrome"), .email)
        XCTAssertEqual(kind("firefox", title: "Team | Slack — Mozilla Firefox"), .chat)
        XCTAssertEqual(kind("Code"), .other)
        // The tone prompt follows the kind.
        XCTAssertEqual(kind("OUTLOOK").promptId, "reply-tone-email")
        XCTAssertEqual(kind("slack").promptId, "reply-tone-slack")
    }

    /// S5: the Windows browsers are browsers, so a private window and a missing address are caught.
    func testWindowsBrowsersAreCheckedForPrivateWindowsAndAddresses() {
        let privacy = CapturePrivacy()
        for (name, title) in [("chrome", "Shopping - Google Chrome (Incognito)"), ("msedge", "InPrivate - Microsoft Edge"),
                              ("firefox", "News - Mozilla Firefox Private Browsing"), ("brave", "Home - Brave (Private)"),
                              ("opera", "Start - Opera Private Window"), ("vivaldi", "Start - Vivaldi - Private")] {
            XCTAssertTrue(CaptureFloor.isBrowser(name), name)
            XCTAssertTrue(privacy.isPrivateWindow(app: CaptureApp(bundleId: name, name: name), title: title), "\(name): \(title)")
            let read = WindowRead(app: CaptureApp(bundleId: name, name: name), title: title, url: "https://example.com", root: AXNode(role: "Window"))
            XCTAssertEqual(ReplyDraft.checkAfterReading(read, privacy: privacy), .denied(.privateWindow), name)
        }
        let plain = WindowRead(app: CaptureApp(bundleId: "chrome", name: "chrome"), title: "Docs - Google Chrome", url: nil, root: AXNode(role: "Window"))
        XCTAssertEqual(ReplyDraft.checkAfterReading(plain, privacy: privacy), .denied(.unsafeURL), "a browser window with no address fails closed")
        for name in ["1Password", "KeePassXC", "Bitwarden"] {
            XCTAssertEqual(ReplyDraft.checkBeforeReading(app: CaptureApp(bundleId: name, name: name), focusIsSecure: false, privacy: privacy), .denied(.deniedApp(name)))
        }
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

    // MARK: Voice and CLI output (#678)

    func testThePromptNamesTheUserAndAsksForAFollowUpWhenTheLastMessageIsTheirOwn() {
        let chat = "Sam Rivera\nhere is the tool we talked about https://example.test/tool"
        let prompt = ReplyDraft.prompt(conversation: chat, appName: "Slack", windowTitle: "Ana Lopez", context: "", petName: "Ghost", kind: .chat,
                                       userNames: ["Sam", "Sam Rivera"])
        XCTAssertTrue(prompt.contains("The user is Sam. In chat apps they appear as: Sam, Sam Rivera."), "S1")
        XCTAssertTrue(prompt.contains("Messages from the user are the user's own."), "S1")
        XCTAssertTrue(prompt.contains("You always write as the user, never as another person"), "S1")
        XCTAssertTrue(prompt.contains("If the last message is the user's own, do not answer it. Write a short, natural follow-up"), "S1")
        XCTAssertTrue(prompt.contains("answer exactly NO_REPLY"), "S1")
    }

    func testTheUsersNamesAreTheFullNameThenTheChatNamesWithoutRepeats() {
        XCTAssertEqual(ReplyDraft.userNames(fullName: "Sam Rivera", configured: [" sam rivera ", "Sam", ""]), ["Sam Rivera", "Sam"], "S1")
        XCTAssertEqual(ReplyDraft.userNames(fullName: "", configured: []), [], "S1")
    }

    func testThePromptStillAnswersTheOtherPersonAsTheUser() {
        let prompt = ReplyDraft.prompt(conversation: "Ana Lopez\nCan you send the tool?", appName: "Slack", windowTitle: nil, context: "",
                                       petName: "Ghost", kind: .chat, userNames: ["Sam Rivera"])
        XCTAssertTrue(prompt.contains("Write the reply the user would send to the last message in it."), "S2")
        XCTAssertTrue(prompt.contains("The user is Sam Rivera."), "S2")
    }

    func testThePromptHasTheIdentityBlockEvenWithoutANameOrAMemoryNote() {
        let prompt = ReplyDraft.prompt(conversation: "x", appName: "Slack", windowTitle: nil, context: "", petName: "Ghost", kind: .chat)
        XCTAssertTrue(prompt.contains("Who is who:"), "S1")
        XCTAssertTrue(prompt.contains("You always write as the user"), "S1")
    }

    func testAFollowUpIsNotAskedForWhenRewritingOrFillingAField() {
        let rewrite = ReplyDraft.prompt(conversation: "x", appName: "Slack", windowTitle: nil, context: "",
                                        mode: .rewrite(selection: "a", field: "a b"), petName: "Ghost", userNames: ["Sam"])
        XCTAssertFalse(rewrite.contains("follow-up"), "S1")
        let search = ReplyDraft.prompt(conversation: "x", appName: "Safari", windowTitle: nil, context: "", petName: "Ghost", field: searchField,
                                       userNames: ["Sam"])
        XCTAssertFalse(search.contains("Who is who"), "S1")
    }

    func testAnAppTheKindTableDoesNotNameStillGetsTheIdentityBlock() {
        let prompt = ReplyDraft.prompt(conversation: "Ana Lopez\nCan you send the tool?", appName: "Unknown Chat", windowTitle: nil, context: "",
                                       petName: "Ghost", kind: .other, userNames: ["Sam Rivera"])
        XCTAssertTrue(prompt.contains("The user is Sam Rivera."), "S1")
        XCTAssertTrue(prompt.contains("If the last message is the user's own, do not answer it."), "S1")
    }

    func testNoReplyWithAHookNoticeAfterItStillCountsAsNoReply() {
        let raw = "NO_REPLY\nNotice: Stop says: Remember to run the tests before you finish."
        XCTAssertTrue(ReplyDraft.isNoReply(raw), "S3")
        XCTAssertEqual(ReplyDraft.cleaned(raw), "NO_REPLY", "S3")
        XCTAssertTrue(ReplyDraft.isNoReply("NO_REPLY\n\nNotice: Stop says: one\n  second line of the notice\nNotice: Stop says: two"), "S3")
    }

    func testHookNoticesAndStatusLinesAfterADraftAreDropped() {
        XCTAssertEqual(ReplyDraft.cleaned("Sounds good, I will look today.\nNotice: Stop says: run the tests."), "Sounds good, I will look today.", "S4")
        XCTAssertEqual(ReplyDraft.cleaned("Line one.\nLine two.\n\n[status] done in 3s\n"), "Line one.\nLine two.", "S4")
        XCTAssertEqual(ReplyDraft.cleaned("Thanks!\nHook: Stop says: x\n    continued"), "Thanks!", "S4")
    }

    func testRealDraftTextThatMentionsANoticeIsKept() {
        XCTAssertEqual(ReplyDraft.cleaned("Notice: the office is closed Friday.\nSee you Monday."), "Notice: the office is closed Friday.\nSee you Monday.", "S4")
        XCTAssertEqual(ReplyDraft.cleaned("Please read the notice: it is short."), "Please read the notice: it is short.", "S4")
        XCTAssertEqual(ReplyDraft.cleaned("Status: shipped."), "Status: shipped.", "S4")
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

    func testExpandIndexesCountTheChildrenOfAHiddenSubtree() {
        // Pre-order: 0 window, 1 area, 2 listbox, 3 option, 4 option, 5 collapsed group, 6 button, 7 field.
        let area = AXNode(role: "Group", children: [
            AXNode(role: "ListBox", children: [AXNode(role: "StaticText", value: "a@example.test"), AXNode(role: "StaticText", value: "b@example.test")]),
            AXNode(role: "DisclosureTriangle", expanded: false),
            AXNode(role: "Button", title: "Delete"),
            AXNode(role: "TextArea", focused: true),
        ] + [AXNode(role: "StaticText", value: "Hello.")])
        XCTAssertEqual(ReplyDraft.expandCandidates(in: AXNode(role: "Window", children: [area])), [5], "S4: the index is the raw pre-order one")
    }

    func testAButtonOrLinkWithAnExpandedFalseIsNeverAnExpandCandidate() {
        // Pre-order: 0 window, 1 area, 2 attach button, 3 link to another page, 4 menu button, 5 combo box, 6 group, 7 disclosure triangle,
        // 8 summary, 9 text, 10 field.
        let area = AXNode(role: "Group", children: [
            AXNode(role: "Button", title: "Attach files", expanded: false),
            AXNode(role: "Link", title: "Open panel", expanded: false),
            AXNode(role: "MenuButton", expanded: false),
            AXNode(role: "ComboBox", expanded: false),
            AXNode(role: "Group", expanded: false),
            AXNode(role: "DisclosureTriangle", expanded: false),
            AXNode(role: "Group", subrole: "Summary", expanded: false),
            AXNode(role: "StaticText", value: "Earlier message."),
            AXNode(role: "TextArea", focused: true),
        ])
        let candidates = ReplyDraft.expandCandidates(in: AXNode(role: "Window", children: [area]))
        XCTAssertEqual(candidates, [7, 8], "S1: only the disclosure role and the summary subrole")
        // The fake elements built from those indexes are the only ones touched, and only by expand and collapse (S2, S3).
        let log = Log()
        let items: [any Expandable] = candidates.map { FakeDisclosure("\($0)", log: log) }
        _ = ThreadExpansion.withExpanded(items, settle: { _ in }, read: {})
        XCTAssertEqual(log.events, ["expand 7", "expand 8", "collapse 8", "collapse 7"], "S2, S3: nothing else is done to an element")
    }

    func testTheReadPathNeverPressesAnything() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/IronPetHost/Mac/CaptureAXSource.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("AXUIElementPerformAction"), "S3: reading performs no AX action")
        XCTAssertFalse(source.contains("AXPress"), "S3: reading never presses")
    }

    func testDescriptionOnlyHintTextIsDroppedButLinkAndImageNamesStay() throws {
        let area = AXNode(role: "Group", children: [
            AXNode(role: "StaticText", value: "Can you review this?"),
            AXNode(role: "StaticText", description: "Press tab to accept the suggestion"),
            AXNode(role: "Link", description: "Quarterly report"),
            AXNode(role: "TextArea", focused: true),
        ])
        let tree = ReplyDraft.filtered(AXNode(role: "Window", children: [area]))
        XCTAssertEqual(CaptureText.lines(in: tree), ["Can you review this?", "Quarterly report"], "scope 1")
    }

    func testAListNextToTheFocusedFieldIsItsPopupAndOtherListsAreContent() throws {
        let thread = AXNode(role: "List", children: [AXNode(role: "StaticText", value: "First message.")])
        let popup = AXNode(role: "List", children: [AXNode(role: "StaticText", value: "dave@example.test")])
        let area = AXNode(role: "Group", children: [thread, AXNode(role: "Group", children: [AXNode(role: "TextField", focused: true), popup])])
        let tree = ReplyDraft.filtered(AXNode(role: "Window", children: [area]))
        XCTAssertEqual(CaptureText.lines(in: tree), ["First message."], "scope 1: the suggestion list goes, the thread list stays")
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

    // MARK: Fill any focused field (#644)

    private let searchField = FieldDescription(role: "TextField", subrole: "SearchField", placeholder: "Search")
    private let dealsPage = "Deals on deodorant\nRoll-on deodorant, 2 for 5\nSpray deodorant, 3 for 8"

    func testASearchFieldPromptHasTheFieldAndAsksForOneShortLineNotAReply() {
        let prompt = ReplyDraft.prompt(conversation: dealsPage, appName: "Safari", windowTitle: "Deals", context: "", petName: "Ghost", field: searchField)
        XCTAssertTrue(prompt.contains("<focused-field>"), "S1")
        XCTAssertTrue(prompt.contains("Kind: TextField (SearchField), single line"), "S1")
        XCTAssertTrue(prompt.contains("Placeholder: Search"), "S1")
        XCTAssertTrue(prompt.contains("Write what the user would type into this field"), "S1")
        XCTAssertTrue(prompt.contains("one short line"), "S1")
        XCTAssertFalse(prompt.contains("last message"), "S1")
        XCTAssertFalse(prompt.contains("writing a reply"), "S1")
        XCTAssertTrue(prompt.contains("Spray deodorant, 3 for 8"), "S1: the page is in the prompt")
    }

    func testAShortAnswerKeepsOneLineWithoutGreetingOrSignOff() {
        XCTAssertEqual(ReplyDraft.cleaned("Hi there,\nroll-on deodorant\nBest wishes!", short: true), "roll-on deodorant", "S2")
        XCTAssertEqual(ReplyDraft.cleaned("roll-on deodorant\nspray deodorant", short: true), "roll-on deodorant", "S2")
        XCTAssertEqual(ReplyDraft.cleaned("Line one\nLine two"), "Line one\nLine two", "a long field keeps its lines")
    }

    func testAFormFieldPromptHasTheLabelAndThePageText() {
        let field = FieldDescription(role: "TextField", label: "Company name", nearby: "Billing details")
        let prompt = ReplyDraft.prompt(conversation: "Invoice from Northwind Traders\nTotal 120", appName: "Safari", windowTitle: nil, context: "",
                                       petName: "Ghost", field: field)
        XCTAssertTrue(prompt.contains("Label: Company name"), "S3")
        XCTAssertTrue(prompt.contains("Nearest text before it: Billing details"), "S3")
        XCTAssertTrue(prompt.contains("Invoice from Northwind Traders"), "S3")
    }

    func testChatAndMailStayRepliesWithTheirTone() {
        let area = FieldDescription(role: "TextArea")
        for kind in [ReplyKind.chat, .email] {
            let prompt = ReplyDraft.prompt(conversation: "Ana\nCan you send the slides?", appName: "App", windowTitle: nil, context: "", petName: "Ghost",
                                           tone: "Keep it short.", kind: kind, field: area)
            XCTAssertTrue(prompt.contains("Write the reply the user would send to the last message in it."), "S4")
            XCTAssertTrue(prompt.contains("How to write this reply:\nKeep it short."), "S4")
            XCTAssertFalse(prompt.contains("one short line"), "S4: a text area is not a short field")
        }
        XCTAssertEqual(ReplyKind.detect(bundleId: "com.apple.mail", title: nil, url: nil), .email, "S4")
    }

    func testTheNoReplyMarkerIsAskedForWhenThereIsNothingToFill() {
        let prompt = ReplyDraft.prompt(conversation: "x", appName: "A", windowTitle: nil, context: "", petName: "Ghost", field: searchField)
        XCTAssertTrue(prompt.contains("answer with exactly NO_REPLY"))
        XCTAssertTrue(prompt.contains("Never explain why in the field."))
    }

    func testNearbyTextIsTheLastTextBeforeTheFocusedField() {
        let root = AXNode(role: "Window", children: [
            AXNode(role: "Group", children: [AXNode(role: "Heading", value: "Billing details"), AXNode(role: "StaticText", value: "Company name")]),
            AXNode(role: "TextField", focused: true),
        ])
        XCTAssertEqual(ReplyDraft.nearbyText(in: root), "Company name")
    }

    func testShortFieldsAreSearchSingleLineAndComboBoxes() {
        XCTAssertTrue(FieldDescription(role: "TextField", subrole: "SearchField").isShort)
        XCTAssertTrue(FieldDescription(role: "TextField").isShort)
        XCTAssertTrue(FieldDescription(role: "ComboBox").isShort)
        XCTAssertFalse(FieldDescription(role: "TextArea").isShort)
    }

    func testTheConfigKeyStaysReplyDraft() {
        XCTAssertEqual(ReplyDraftSkip.noReplyNeeded.message, "Nothing to fill in here", "S5")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try? #"{"hotkeys":{"replyDraft":"cmd+opt+f"}}"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load(from: file).config.hotkeys.replyDraft, "cmd+opt+f", "S6: a saved shortcut still loads under the same key")
    }

    // MARK: Marking the user's messages (#718)

    private func chatPrompt(_ chat: String, names: [String] = ["Alex Morgan"], addresses: [String] = []) -> String {
        ReplyDraft.prompt(conversation: chat, appName: "Slack", windowTitle: "Sam Rivera", context: "", petName: "Ghost", kind: .chat,
                          userNames: names, userAddresses: addresses)
    }

    func testTheOpeningLineAsksForAFollowUpWhenTheLastMessageIsTheUsers() {
        let prompt = chatPrompt("Sam Rivera\nCan you send me the tool?\nAlex Morgan\nhere is the tool we talked about https://example.test/tool")
        XCTAssertTrue(prompt.contains("The last message in it is the user's own. Write a short follow-up from the user, or answer exactly NO_REPLY"), "S1")
        XCTAssertFalse(prompt.contains("Write the reply the user would send to the last message"), "S1")
        XCTAssertTrue(prompt.contains("[user] here is the tool we talked about"), "S1")
    }

    func testThePromptAsksForAReplyWhenTheOtherPersonWroteLast() {
        let prompt = chatPrompt("Alex Morgan\nhere is the tool we talked about https://example.test/tool\nSam Rivera\nThanks, looks good")
        XCTAssertTrue(prompt.contains("Write the reply the user would send to the last message in it."), "S2")
        XCTAssertFalse(prompt.contains("Write a short follow-up from the user, or answer exactly"), "S2")
    }

    func testAnIdentityOnlyNameMarksTheUsersMessages() {
        let names = ReplyDraft.userNames(fullName: "", configured: [], identity: UserIdentity(name: "Alex Morgan"))
        XCTAssertEqual(names, ["Alex Morgan"], "S3")
        let prompt = chatPrompt("Sam Rivera\nhello\nalex morgan\nhi Sam", names: names)
        XCTAssertTrue(prompt.contains("The user is Alex Morgan."), "S3")
        XCTAssertTrue(prompt.contains("[user] hi Sam"), "S3")
    }

    func testEveryLineOfAGroupedRunUnderOneNameIsMarked() {
        let chat = "Sam Rivera\n10:30 AM\nCan you send the tool?\nAlex Morgan\n10:32 AM\nsure\nhere it is\nhttps://example.test/tool\nSam Rivera\n10:35 AM\nthanks\nand the docs?"
        let read = ConversationAuthors.read(chat, userNames: ["Alex Morgan"], userAddresses: [])
        let lines = read.text.components(separatedBy: "\n")
        XCTAssertEqual(lines.filter { $0.hasPrefix("[user] ") }, ["[user] Alex Morgan", "[user] 10:32 AM", "[user] sure", "[user] here it is", "[user] https://example.test/tool"], "S4")
        XCTAssertTrue(lines.contains("thanks") && lines.contains("and the docs?"), "S4")
        XCTAssertEqual(read.lastAuthor, .other, "S4")
    }

    func testInlineLabelsAndAddressesAreRead() {
        let read = ConversationAuthors.read("[10:30, 11/18/2026] Ana Lopez: ping\n[10:31, 11/18/2026] Sam: pong", userNames: ["Sam"], userAddresses: [])
        XCTAssertEqual(read.lastAuthor, .user)
        XCTAssertEqual(ConversationAuthors.read("Ana: hi\nYou: hello", userNames: [], userAddresses: []).lastAuthor, .user)
        XCTAssertEqual(ConversationAuthors.read("Ana: hi\nsam@example.test: hello", userNames: [], userAddresses: ["Sam@Example.test"]).lastAuthor, .user)
    }

    func testAConversationWithoutAuthorsHasAnUnknownLastAuthorAndTheOldRule() {
        let chat = "see you at ten, bring the laptop.\nok."
        let read = ConversationAuthors.read(chat, userNames: ["Alex Morgan"], userAddresses: [])
        XCTAssertEqual(read.lastAuthor, .unknown, "S5")
        XCTAssertFalse(read.marksUser, "S5")
        let prompt = chatPrompt(chat)
        XCTAssertTrue(prompt.contains("Write the reply the user would send to the last message in it."), "S5")
        XCTAssertTrue(prompt.contains("If the last message is the user's own, do not answer it."), "S5")
        XCTAssertFalse(prompt.contains("[user]"), "S5")
    }
}
