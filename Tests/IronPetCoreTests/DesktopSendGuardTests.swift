import XCTest
@testable import IronPetCore

/// S140-S143: what counts as sending a message to a person, on synthetic windows. The guard is pure, so each case builds the tree
/// the app would show and asks what the move would do.
final class DesktopSendGuardTests: XCTestCase {
    private let chatApp = CaptureApp(bundleId: "com.example.talk", name: "Talk", pid: 10)

    private func window(_ children: [AXNode], title: String = "Window") -> AXNode { AXNode(role: "Window", title: title, children: children) }
    private func field(_ title: String, value: String = "", role: String = "TextField", subrole: String? = nil, focused: Bool = false, description: String? = nil) -> AXNode {
        var node = AXNode(role: role, subrole: subrole, title: title, value: value, description: description)
        node.focused = focused
        return node
    }
    private func button(_ title: String) -> AXNode { AXNode(role: "Button", title: title) }

    private func review(_ move: DesktopSendGuard.Move, in root: AXNode, target: AXNode? = nil, app: CaptureApp? = nil, title: String? = nil,
                        payload: String? = nil) -> DesktopSendGuard.Review? {
        DesktopSendGuard.review(move: move, app: app ?? chatApp, ownBundleId: "com.ironpet.app", windowTitle: title ?? root.title ?? "", root: root, target: target, payload: payload)
    }

    // MARK: Compose fields in a chat

    func testAComposeFieldAsksForEveryWayOfSubmitting() {
        let compose = field("Compose message", value: "see you at six", focused: true)
        let send = button("Send")
        let root = window([compose, send], title: "Danilo")
        XCTAssertEqual(review(.returnKey, in: root, target: compose)?.question, "Send \"see you at six\" to Danilo?")
        XCTAssertEqual(review(.commandReturn, in: root, target: compose)?.question, "Send \"see you at six\" to Danilo?")
        XCTAssertEqual(review(.press, in: root, target: send)?.question, "Send \"see you at six\" to Danilo?")
        XCTAssertEqual(review(.click, in: root, target: send)?.question, "Send \"see you at six\" to Danilo?")
        XCTAssertEqual(review(.drag, in: root, target: compose, payload: "photo.png")?.question, "Send \"photo.png\" to Danilo?", "a drop onto the field names what is dropped")
    }

    func testAReactionCountsAsSending() {
        let compose = field("Compose message", value: "")
        let thumbs = button("\u{1F44D}")
        let root = window([compose, thumbs], title: "Danilo")
        XCTAssertEqual(review(.press, in: root, target: thumbs)?.question, "Send the reaction \"\u{1F44D}\" to Danilo?")
        XCTAssertEqual(review(.click, in: root, target: button("React with thumbs up"))?.question.hasPrefix("Send the reaction"), true)
        XCTAssertNil(review(.press, in: root, target: button("Add reaction")), "opening the picker sends nothing")
        XCTAssertNil(review(.press, in: root, target: button("1")), "a digit is not an emoji")
    }

    func testAChannelFieldNamesTheChannel() {
        let compose = field("Message #general", value: "lunch?", focused: true)
        let root = window([compose], title: "Team - Talk")
        XCTAssertEqual(review(.returnKey, in: root, target: compose)?.question, "Send \"lunch?\" to #general?")
    }

    func testTheFieldsOwnNameBeatsTheWindowTitle() {
        let compose = field("Message Nora", value: "hi", focused: true)
        XCTAssertEqual(review(.returnKey, in: window([compose], title: "Danilo"), target: compose)?.question, "Send \"hi\" to Nora?")
    }

    func testAnUnreadableRecipientIsSaidInTheQuestion() {
        let compose = field("Type a message", value: "on my way", focused: true)
        let unnamed = review(.returnKey, in: window([compose], title: "Talk"), target: compose)
        XCTAssertEqual(unnamed?.question, "Send \"on my way\"? I cannot tell who it goes to.")
        let blank = field("Type a message", value: "", focused: true)
        XCTAssertEqual(review(.returnKey, in: window([blank], title: "Danilo"), target: blank)?.question, "Send a message to Danilo? I cannot read what it says.")
        XCTAssertEqual(review(.returnKey, in: window([blank], title: "Talk"), target: blank)?.question, "Send a message? I cannot read what it says or who gets it.")
    }

    func testALongMessageIsCutAndAMultiLineOneIsOneLine() {
        let long = field("Compose message", value: "line one\nline two " + String(repeating: "x", count: 200), focused: true)
        let question = review(.returnKey, in: window([long], title: "Danilo"), target: long)?.question ?? ""
        XCTAssertTrue(question.hasPrefix("Send \"line one line two xxx"), question)
        XCTAssertFalse(question.contains("\n"))
        XCTAssertTrue(question.contains("\u{2026}"), "a message over 200 characters is cut")
        XCTAssertLessThan(question.count, 240)
    }

    func testReplyAndPostButtonsAskButAReplyWithNothingWrittenDoesNot() {
        let compose = field("Write a reply", value: "thanks", focused: true)
        let reply = button("Reply")
        XCTAssertNotNil(review(.press, in: window([compose, reply], title: "Danilo"), target: reply))
        XCTAssertNotNil(review(.press, in: window([compose, button("Post")], title: "Danilo"), target: button("Post")))
        let empty = field("Write a reply", value: "")
        XCTAssertNil(review(.press, in: window([empty, reply], title: "Danilo"), target: reply), "opens a reply, the field is empty")
        XCTAssertNotNil(review(.press, in: window([empty, button("Send")], title: "Danilo"), target: button("Send")), "Send always asks")
    }

    // MARK: Mail

    func testAMailWindowAsksForItsBodyAndNamesTheRecipient() {
        let to = field("To", value: "nora@example.com")
        let subject = field("Subject", value: "Sunday")
        let body = field("", value: "The walk is at ten.", role: "TextArea", focused: true)
        let root = window([to, subject, body], title: "New Message")
        let question = review(.returnKey, in: root, target: body)?.question
        XCTAssertEqual(question, "Send \"The walk is at ten.\" to nora@example.com?")
        XCTAssertEqual(review(.commandReturn, in: root, target: body)?.question, question)
        XCTAssertNil(review(.returnKey, in: root, target: subject), "Return in the subject moves on, it sends nothing")
        XCTAssertNil(review(.returnKey, in: root, target: to))
    }

    // MARK: What does not ask

    func testASearchFieldAnAddressBarAndAFormDoNotAsk() {
        let search = field("Search", value: "dinner", subrole: "SearchField", focused: true)
        XCTAssertNil(review(.returnKey, in: window([search]), target: search))
        let address = field("Address and search bar", value: "example.com", focused: true)
        XCTAssertNil(review(.returnKey, in: window([address]), target: address))
        let name = field("First name", value: "Nora", focused: true)
        XCTAssertNil(review(.returnKey, in: window([name]), target: name))
        let find = field("Find in page", value: "x", focused: true)
        XCTAssertNil(review(.returnKey, in: window([find, field("Message", value: "kept")]), target: find), "a search field beside a message field is still a search field")
    }

    func testATerminalAndAnEditorDoNotAsk() {
        let line = field("", value: "ls", role: "TextArea", focused: true)
        let terminal = CaptureApp(bundleId: "com.apple.Terminal", name: "Terminal", pid: 2)
        XCTAssertNil(review(.returnKey, in: window([line]), target: line, app: terminal))
        XCTAssertNil(review(.press, in: window([line, button("Send")]), target: button("Send"), app: terminal))
        // Unknown bundle id: the window title and the field's label say terminal.
        let shell = field("Shell", value: "ls", role: "TextArea", focused: true)
        XCTAssertNil(review(.returnKey, in: window([shell]), target: shell, title: "nora \u{2014} -zsh \u{2014} 80x24"))
        let source = field("Source Editor", value: "let x = 1", role: "TextArea", focused: true)
        XCTAssertNil(review(.returnKey, in: window([source]), target: source))
        let editor = CaptureApp(bundleId: "com.apple.dt.Xcode", name: "Editor", pid: 3)
        XCTAssertNil(review(.returnKey, in: window([line]), target: line, app: editor))
    }

    func testAWindowTitleNeverMakesAChatATerminal() {
        // A channel called bash-help, in a chat whose message field names nothing the rule knows.
        let compose = field("", value: "try sudo", role: "TextArea", focused: true)
        XCTAssertNotNil(review(.returnKey, in: window([compose]), target: compose, title: "bash-help - Team - Talk"))
        XCTAssertNotNil(review(.returnKey, in: window([compose]), target: compose, title: "ssh"))
    }

    func testTheMailShortcutAsksOnlyInAMailWindow() {
        let mail = CaptureApp(bundleId: "com.apple.mail", name: "Mail", pid: 4)
        let body = field("", value: "see attached", role: "TextArea", focused: true)
        XCTAssertNotNil(review(.mailSend, in: window([field("To", value: "nora@example.com"), field("Subject", value: "x"), body]), target: body, app: mail))
        XCTAssertNil(review(.mailSend, in: window([body]), target: body), "in a chat window the shortcut means nothing")
    }

    func testAnIconInsideASendButtonCountsAsAControlNode() {
        XCTAssertTrue(DesktopSendGuard.couldBeControl(button("Send")))
        XCTAssertTrue(DesktopSendGuard.couldBeControl(button("\u{1F44D}")))
        XCTAssertFalse(DesktopSendGuard.couldBeControl(button("Add reaction")))
        XCTAssertFalse(DesktopSendGuard.couldBeControl(field("Send", role: "TextField")), "a field is not a control")
    }

    func testTheAppsOwnChatAndAnAssistantsChatAreNotAPerson() {
        let compose = field("Message", value: "hello", focused: true)
        let own = CaptureApp(bundleId: "com.ironpet.app", name: "ironpet", pid: 4)
        XCTAssertNil(review(.returnKey, in: window([compose]), target: compose, app: own))
        let assistant = CaptureApp(bundleId: "com.anthropic.claudefordesktop", name: "Assistant", pid: 5)
        XCTAssertNil(review(.returnKey, in: window([compose]), target: compose, app: assistant))
        XCTAssertNil(review(.press, in: window([compose, button("Send")]), target: button("Send"), app: assistant))
        // The same field on an assistant's web page.
        let page = AXNode(role: "WebArea", url: "https://claude.ai/chat/1", children: [compose])
        let browser = CaptureApp(bundleId: "com.google.Chrome", name: "Browser", pid: 6)
        XCTAssertNil(review(.returnKey, in: window([page]), target: compose, app: browser))
        // And on another page, the same field asks.
        let other = AXNode(role: "WebArea", url: "https://chat.example.org/room", children: [compose])
        XCTAssertNotNil(review(.returnKey, in: window([other]), target: compose, app: browser))
    }

    // MARK: Cannot tell

    func testAnUnknownFieldAsks() {
        let odd = field("Whatever", value: "hello", focused: true)
        XCTAssertEqual(review(.returnKey, in: window([odd], title: "Danilo"), target: odd)?.question, "Send \"hello\"? I cannot tell who it goes to.")
        let nameless = field("", value: "", focused: true)
        XCTAssertNotNil(review(.returnKey, in: window([nameless]), target: nameless))
    }

    func testAnUnreadableFocusAsksInAPageAndInAnUnknownApp() {
        let browser = CaptureApp(bundleId: "org.mozilla.firefox", name: "Browser", pid: 7)
        let page = AXNode(role: "WebArea", url: "https://example.org/", children: [button("Next")])
        XCTAssertNotNil(review(.returnKey, in: window([page]), target: nil, app: browser))
        XCTAssertNotNil(review(.returnKey, in: window([button("Next")]), target: nil), "S143: where the field cannot be placed, it asks")
    }

    func testAPlainButtonAndAListDoNotAsk() {
        let next = button("Next")
        XCTAssertNil(review(.press, in: window([next]), target: next))
        XCTAssertNil(review(.click, in: window([next]), target: next))
        let row = AXNode(role: "Row", title: "Inbox")
        XCTAssertNil(review(.returnKey, in: window([row]), target: row))
        XCTAssertNil(review(.drag, in: window([next]), target: next))
    }

    // MARK: The yes rule

    // MARK: Review fixes

    func testALinkToAnAssistantInAPageDoesNotMakeItAnAssistantChat() {
        let browser = CaptureApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 11)
        var link = AXNode(role: "Link", title: "ask chatgpt")
        link.url = "https://chatgpt.com/"
        let compose = field("Reply", value: "ok", focused: true)
        var page = window([link, compose], title: "Inbox")
        page.url = "https://mail.example.com/inbox"
        XCTAssertNotNil(review(.returnKey, in: page, target: compose, app: browser))
        var chat = window([compose], title: "ChatGPT")
        chat.url = "https://chatgpt.com/c/1"
        XCTAssertNil(review(.returnKey, in: chat, target: compose, app: browser), "the page itself is an assistant")
    }

    func testCommandReturnAsksInAFormFieldButNotInASearchField() {
        let subject = field("Subject", value: "hi", focused: true)
        let compose = field("Compose message", value: "x")
        let root = window([subject, compose], title: "Danilo")
        XCTAssertNotNil(review(.commandReturn, in: root, target: subject))
        let search = field("Search", value: "x", role: "SearchField", focused: true)
        XCTAssertNil(review(.commandReturn, in: window([search]), target: search))
    }

    func testAChannelNamedLikeASearchIsStillAMessageField() {
        let compose = field("Message #search-help", value: "hi", focused: true)
        XCTAssertEqual(review(.returnKey, in: window([compose], title: "Team"), target: compose)?.question, "Send \"hi\" to #search-help?")
        let search = field("Search messages", value: "hi", focused: true)
        XCTAssertNil(review(.returnKey, in: window([search], title: "Team"), target: search))
    }

    func testAnUnreadableFocusInAnUnknownAppAsks() {
        XCTAssertNotNil(review(.returnKey, in: window([button("Share")], title: "Talk"), target: nil))
        let group = AXNode(role: "Group", title: "")
        XCTAssertNotNil(review(.returnKey, in: window([group], title: "Talk"), target: group))
    }

    func testALabelOrTitleCannotMakeAMessageFieldATerminalOrEditor() {
        let compose = field("Message", value: "hi", focused: true)
        XCTAssertNotNil(review(.returnKey, in: window([compose], title: "#shell-scripts"), target: compose))
        let browser = CaptureApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 11)
        let rich = field("Rich text editor", value: "hi", role: "TextArea", focused: true)
        XCTAssertNotNil(review(.returnKey, in: window([rich], title: "zsh - help desk"), target: rich, app: browser))
    }

    func testAFieldCalledMessageBodyHasNoRecipientNamedBody() {
        let compose = field("Message Body", value: "hi", focused: true)
        XCTAssertEqual(review(.returnKey, in: window([compose], title: "Inbox"), target: compose)?.question, "Send \"hi\"? I cannot tell who it goes to.")
    }

    func testALongMessageIsShownInMoreThanEightyCharacters() {
        let text = String(repeating: "word ", count: 30)
        let compose = field("Compose message", value: text, focused: true)
        let question = review(.returnKey, in: window([compose], title: "Danilo"), target: compose)?.question ?? ""
        XCTAssertTrue(question.contains("word word word word word word word word word word word word word word word word word word word word"), question)
    }

    @MainActor
    func testAnEchoOfTheQuestionAndOtherTalkNeverCountAsYes() async {
        let compose = field("Compose message", value: "yes", focused: true)
        let question = review(.returnKey, in: window([compose], title: "Danilo"), target: compose)?.question ?? ""
        XCTAssertEqual(question, "Send \"yes\" to Danilo?")
        XCTAssertEqual(DesktopAnswer.verdict(question), .unclear, "the question read back is not an answer")
        XCTAssertEqual(DesktopAnswer.verdict("Send yes to Danilo"), .unclear)
        XCTAssertEqual(DesktopAnswer.verdict("hmm maybe"), .unclear)
        XCTAssertFalse(DesktopAnswer.isYes(question))
        XCTAssertFalse(DesktopAnswer.isYes("yes to Danilo"))
        XCTAssertTrue(DesktopAnswer.isYes("yes"))
        XCTAssertEqual(DesktopAnswer.verdict("no"), .no)
    }
}

/// CHANGE55: which fields hold a `done` back until the edit is committed.
final class DesktopOpenEditFieldTests: XCTestCase {
    private func node(_ role: String, title: String? = nil, subrole: String? = nil) -> AXNode {
        var n = AXNode(role: role, title: title)
        n.subrole = subrole
        return n
    }
    private func holds(_ target: AXNode, bundle: String = "com.apple.iCal", own: String = "", siblings: [AXNode] = []) -> Bool {
        let root = AXNode(role: "Window", title: "w", children: [target] + siblings)
        return DesktopSendGuard.opensEditGuard(app: CaptureApp(bundleId: bundle, name: "App", pid: 1), ownBundleId: own, windowTitle: "w", root: root, target: target)
    }

    func testADateFieldAndAPlainTextFieldHold() {
        XCTAssertTrue(holds(node("DateTimeArea")))
        XCTAssertTrue(holds(node("TextField", title: "Title")))
    }

    func testSearchFieldsAddressBarsAndComposeFieldsDoNot() {
        XCTAssertFalse(holds(node("TextField", title: "Search")))
        XCTAssertFalse(holds(node("TextField", subrole: "AXSearchField")))
        XCTAssertFalse(holds(node("TextField", title: "Address and search bar")))
        XCTAssertFalse(holds(node("TextField", title: "Message to Nora")))
    }

    func testChatMailAssistantTerminalAndOwnAppsDoNot() {
        for bundle in ["com.apple.Terminal", "com.apple.mail", "com.anthropic.claudefordesktop"] {
            XCTAssertFalse(holds(node("TextField", title: "Name"), bundle: bundle), bundle)
        }
        XCTAssertFalse(holds(node("TextField", title: "Name"), bundle: "dev.ironpet.bench", own: "dev.ironpet.bench"), "ironpet itself")
        XCTAssertFalse(holds(node("TextField", title: "Name"), bundle: "com.example.chat", siblings: [node("TextField", title: "Message #general")]),
                       "a window that holds a message field is a chat")
    }
}

