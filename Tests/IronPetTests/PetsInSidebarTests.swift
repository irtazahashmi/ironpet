import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// Several pets share the one main window: a sidebar row for each pet, one chat on screen at a time, and each pet's chat keeps
/// its own draft, scroll place and session.
@MainActor
final class PetsInSidebarTests: XCTestCase {
    private let bunnyID = "agent_bunny"
    private let foxID = "agent_fox"

    private func pet(_ id: String, name: String?, mood: PetMood? = nil) -> WindowPet {
        let harness = ChatHarness(session: ChatSession(restore: false, agentID: id))
        return WindowPet(agentID: id, name: name, avatar: id == AgentOwner.defaultID ? nil : AvatarSprite(path: "/tmp/\(id).png"),
                         model: harness.model, mood: mood)
    }

    private func two() -> [WindowPet] { [pet(AgentOwner.defaultID, name: nil), pet(bunnyID, name: "Bunny")] }

    private func model() -> IronPetWindowModel {
        IronPetWindowModel(defaults: makeTestDefaults("pets-sidebar").defaults)
    }

    // MARK: S1, S11, S12, the rows

    func testTwoPetsGetARowEachWhereChatWas() {
        let sections: [IronPetSection] = [.chat, .agents, .inbox]
        let rows = SidebarRow.rows(sections: sections, dashboards: [], pets: two(), selectedPet: bunnyID, petName: "Ghost") { _ in 0 }
        XCTAssertEqual(rows.map(\.id), ["chat:\(AgentOwner.defaultID)", "chat:\(bunnyID)", "agents", "inbox"])
        XCTAssertEqual(rows.map(\.title), ["Ghost", "Bunny", "Agents", "Inbox"])
        XCTAssertFalse(rows.contains { $0.id == "chat" }, "no separate Chat row")
        XCTAssertEqual(rows.compactMap(\.agentID), [AgentOwner.defaultID, bunnyID])
        XCTAssertEqual(rows[1].avatar, AvatarSprite(path: "/tmp/\(bunnyID).png"))
    }

    func testOnePetKeepsTheChatRow() {
        let rows = SidebarRow.rows(sections: [.chat, .inbox], dashboards: [], pets: [pet(AgentOwner.defaultID, name: nil)], petName: "Ghost") { _ in 0 }
        XCTAssertEqual(rows.map(\.id), ["chat", "inbox"])
        XCTAssertEqual(rows[0].title, "Chat")
        XCTAssertEqual(rows[0].symbol, IronPetSection.chat.symbol)
        XCTAssertNil(rows[0].agentID)
        XCTAssertEqual(SidebarRow.rows(sections: [.chat], dashboards: [], count: { _ in 0 }).map(\.id), ["chat"], "no pets listed, as in a preview")
    }

    func testASavedOrderKeepsInboxAbovePetsAndEveryShortcut() {
        let defaults = makeTestDefaults("pets-order").defaults
        let window = IronPetWindowModel(defaults: defaults)
        let available: [IronPetSection] = [.chat, .agents, .alerts, .inbox]
        window.moveRow(.inbox, before: .chat, in: available)
        let sections = window.sidebarRows(available)
        XCTAssertEqual(sections.first, .inbox)
        let rows = SidebarRow.rows(sections: sections, dashboards: [], pets: two(), petName: "Ghost") { _ in 0 }
        XCTAssertEqual(rows.map(\.title), ["Inbox", "Ghost", "Bunny", "Agents", "Alerts"])
        XCTAssertEqual(IronPetSection.forShortcut("2", in: sections), .chat, "Chat keeps its digit")
        XCTAssertEqual(IronPetSection.forShortcut("1", in: sections), .inbox)
        XCTAssertEqual(IronPetSection.forShortcut("3", in: sections), .agents)
    }

    // MARK: S2, the rail

    func testARailIconNamesThePetAndCarriesChatsShortcut() {
        let sections: [IronPetSection] = [.chat, .inbox]
        let rows = SidebarRow.rows(sections: sections, dashboards: [], pets: two(), petName: "Ghost") { _ in 0 }
        let label = rows[1].railLabel(in: sections, modifiers: .command)
        XCTAssertEqual(label.name, "Bunny")
        XCTAssertEqual(label.shortcut, "⌘1")
        XCTAssertEqual(rows[1].hint(in: sections, modifiers: .command), "Bunny (⌘1)")
    }

    // MARK: S6, S7, the dots

    func testARowShowsItsPetsMood() {
        let list = [pet(AgentOwner.defaultID, name: nil, mood: .working), pet(bunnyID, name: "Bunny", mood: .needsInput),
                    pet(foxID, name: "Fox", mood: .done)]
        let rows = SidebarRow.rows(sections: [.chat], dashboards: [], pets: list, selectedPet: foxID, petName: "Ghost") { _ in 0 }
        XCTAssertEqual(rows.map(\.petState), [.working, .attention, .none], "the chat on screen needs no dot")
    }

    func testTheWindowFollowsMoodChanges() {
        let window = model()
        window.setPets(two())
        window.setMoods([bunnyID: .done])
        XCTAssertEqual(window.pets.map(\.mood), [nil, .done])
        window.setMoods([bunnyID: nil, "gone": .working])
        XCTAssertEqual(window.pets.map(\.mood), [nil, nil])
    }

    func testAChatThatIsNotShownKeepsReceivingItems() async throws {
        let shown = ChatHarness(session: ChatSession(restore: false))
        let hidden = ChatHarness(session: ChatSession(restore: false, agentID: bunnyID))
        shown.session.isVisible = true
        hidden.session.isVisible = false
        hidden.session.items.append(.init(kind: .assistant("Done while you were away")))
        await hidden.model.settle()
        XCTAssertEqual(hidden.model.items.count, 1)
        XCTAssertEqual(hidden.session.items.count, 1)
        XCTAssertTrue(shown.model.items.isEmpty)
    }

    // MARK: S10, the selection

    func testTurningOffTheSelectedPetLeavesAgentOnesChat() {
        let window = model()
        window.setPets(two())
        window.open(pet: bunnyID)
        XCTAssertEqual(window.chatAgentID, bunnyID)
        XCTAssertEqual(window.selectedRowID, "chat:\(bunnyID)")
        window.setPets([two()[0]])
        XCTAssertEqual(window.chatAgentID, AgentOwner.defaultID)
        XCTAssertEqual(window.section, .chat)
        XCTAssertEqual(window.selectedRowID, "chat", "one pet: the plain Chat row")
    }

    func testOpeningAPetThatIsNotListedOpensAgentOne() {
        let window = model()
        window.setPets(two())
        window.section = .inbox
        window.open(pet: "gone")
        XCTAssertEqual(window.chatAgentID, AgentOwner.defaultID)
        XCTAssertEqual(window.section, .chat)
    }

    func testTheSelectedChatIsTheSelectedPetsModel() {
        let list = two()
        let window = model()
        window.setPets(list)
        XCTAssertTrue(window.selectedChat(fallback: nil) === list[0].model)
        window.open(pet: bunnyID)
        XCTAssertTrue(window.selectedChat(fallback: nil) === list[1].model)
    }

    // MARK: S13, dragging

    func testMovingAPetRowMovesTheChatSection() {
        let sections: [IronPetSection] = [.chat, .agents, .inbox]
        let rows = SidebarRow.rows(sections: sections, dashboards: [], pets: two(), petName: "Ghost") { _ in 0 }
        // Rows: Ghost, Bunny, Agents, Inbox. Bunny dropped after Agents.
        let down = SidebarRow.sectionMove(rows: rows, offsets: IndexSet(integer: 1), destination: 3)
        XCTAssertEqual(down?.offsets, IndexSet(integer: 0))
        XCTAssertEqual(down?.destination, 2)
        // Inbox dropped between the two pet rows lands before the pets.
        let between = SidebarRow.sectionMove(rows: rows, offsets: IndexSet(integer: 3), destination: 1)
        XCTAssertEqual(between?.offsets, IndexSet(integer: 2))
        XCTAssertEqual(between?.destination, 0)
        // Both pet rows together are one section.
        let both = SidebarRow.sectionMove(rows: rows, offsets: IndexSet([0, 1]), destination: 4)
        XCTAssertEqual(both?.offsets, IndexSet(integer: 0))
        XCTAssertEqual(both?.destination, 3)
        let layout = model()
        layout.moveRows(from: both!.offsets, to: both!.destination, in: sections)
        XCTAssertEqual(layout.sidebarRows(sections), [.agents, .inbox, .chat])
    }

    // MARK: S4, drafts

    func testEachPetsChatKeepsItsOwnDraftAndAttachments() throws {
        let list = two()
        let window = model()
        window.setPets(list)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pets-sidebar-\(UUID().uuidString).txt")
        list[0].model.draft.text = "half a message to Ghost"
        list[0].model.attachments = [file]
        window.open(pet: bunnyID)
        XCTAssertEqual(window.selectedChat(fallback: nil)?.draft.text, "", "Bunny's composer is its own")
        XCTAssertEqual(window.selectedChat(fallback: nil)?.attachments, [])
        list[1].model.draft.text = "to Bunny"
        window.open(pet: AgentOwner.defaultID)
        XCTAssertEqual(window.selectedChat(fallback: nil)?.draft.text, "half a message to Ghost")
        XCTAssertEqual(window.selectedChat(fallback: nil)?.attachments, [file])
        XCTAssertEqual(list[1].model.draft.text, "to Bunny")
    }

    // MARK: S9, voice

    func testSelectingARowMakesItsPetActiveAndVoiceGoesToItsChat() async throws {
        let registry = AgentRegistry(database: APITestSupport.memoryDatabase())
        let bunny = try registry.create(name: "Bunny", agentCli: "claude")
        let ghostHarness = ChatHarness(session: ChatSession(restore: false))
        let bunnyHarness = ChatHarness(session: ChatSession(restore: false, agentID: bunny.id))
        let hub = AgentChats(defaultChat: ghostHarness.api, registry: registry, makeSession: { _ in bunnyHarness.session })
        let supervisor = AgentSupervisor(registry: registry, launcher: hub)
        supervisor.reconcile()
        addTeardownBlock { supervisor.stopAll() }
        // What the sidebar calls when a pet's row is picked: the app's `selectAgent`.
        var actions = SessionActions.none
        actions.onSelectPet = { id in try? hub.select(active: id) }
        actions.onSelectPet(bunny.id)
        XCTAssertEqual(hub.activeAgentID, bunny.id)
        var routed: [String] = []
        let router = VoiceTranscriptRouter(activeAgent: { hub.activeAgentID },
                                           model: { id in routed.append(id); return id == bunny.id ? bunnyHarness.model : ghostHarness.model })
        router.route("hello Bunny")
        XCTAssertEqual(routed.first, bunny.id)
    }
}

/// Local only: these open the real window.
@MainActor
final class PetsInSidebarWindowTests: XCTestCase {
    private let bunnyID = "agent_bunny"
    private var savedFrame: String?
    /// What the app's `selectAgent` and `openAgentChat` were asked for.
    private var selected: [String] = []

    override func setUpWithError() throws {
        try CISkip.unlessLocal()
        savedFrame = UserDefaults.standard.string(forKey: IronPetPanel.defaultFrameKey)
    }

    override func tearDown() {
        if let savedFrame { UserDefaults.standard.set(savedFrame, forKey: IronPetPanel.defaultFrameKey) } else {
            UserDefaults.standard.removeObject(forKey: IronPetPanel.defaultFrameKey)
        }
        super.tearDown()
    }

    private func spin(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }

    /// Two controllers wired as `AppDelegate+Agents` wires them: Bunny hands every window request to agent 1's.
    private func wire() -> (ghost: PetController, bunny: PetController, ghostChat: ChatViewModel, bunnyChat: ChatViewModel, bunnySession: ChatSession) {
        let ghostHarness = ChatHarness(session: ChatSession(restore: false))
        let ghostChat = ghostHarness.model
        let bunnySession = ChatSession(restore: false, agentID: bunnyID)
        let bunnyChat = ChatHarness(session: bunnySession).model
        let ghost = PetController(store: SessionStore(), signals: SignalStore())
        ghost.chatModel = ghostChat
        ghost.chat = ghostHarness.session
        ghost.windowModel.setPets([WindowPet(agentID: AgentOwner.defaultID, name: nil, avatar: nil, model: ghostChat, mood: nil),
                                   WindowPet(agentID: bunnyID, name: "Bunny", avatar: nil, model: bunnyChat, mood: nil)])
        let bunny = PetController(store: SessionStore(), signals: SignalStore(), agentID: bunnyID, sprite: nil, offsetX: 0)
        bunny.host = .hosted(by: ghost, agent: bunnyID) { [weak self, weak ghost] id in
            self?.selected.append(id)
            ghost?.showChat(of: id)
        }
        bunny.onSelected = { [weak self] in self?.selected.append("selected") }
        bunny.onChatToggle = { bunny.showWindow(.chat) }
        return (ghost, bunny, ghostChat, bunnyChat, bunnySession)
    }

    func testPickingAnotherPetShowsItsChatInTheSameWindow() throws {
        let w = wire()
        defer { w.ghost.closeWindow() }
        w.ghost.showWindow(.chat)
        XCTAssertEqual(w.ghost.windowModel.chatAgentID, AgentOwner.defaultID)
        XCTAssertTrue(w.ghost.isChatVisible)
        w.bunny.handleClick()
        spin(0.3)
        XCTAssertEqual(w.ghost.windowModel.chatAgentID, bunnyID)
        XCTAssertTrue(w.bunny.isChatVisible, "Bunny's chat is the page on screen")
        XCTAssertFalse(w.bunny.hasBuiltWindow, "Bunny has no window of its own")
        XCTAssertEqual(w.ghost.windowModel.selectedChat(fallback: nil).map(ObjectIdentifier.init), ObjectIdentifier(w.bunnyChat))
        // Bunny's other requests reach agent 1's window too.
        w.bunny.showWindow(.inbox)
        XCTAssertEqual(w.ghost.windowModel.section, .inbox)
        w.bunny.openNotification("n1")
        XCTAssertEqual(w.ghost.windowModel.focusNotification, "n1")
        XCTAssertFalse(w.bunny.hasBuiltWindow)
    }

    /// S8: the menu bar item, the pet menu item, a click on the pet or its bubble, and a notification about it all land on Bunny in
    /// agent 1's window and build no window for Bunny.
    func testEveryWayToOpenBunnysChatSelectsItInAgentOnesWindow() throws {
        let w = wire()
        defer { w.ghost.closeWindow() }
        func reset() {
            w.ghost.windowModel.open(pet: AgentOwner.defaultID)
            selected = []
        }
        // The menu bar's "Chat with Bunny" is `openAgentChat`: select the agent, then show its chat in agent 1's window.
        reset()
        selected.append("select:" + bunnyID)
        w.ghost.showChat(of: bunnyID)
        XCTAssertEqual(w.ghost.windowModel.chatAgentID, bunnyID)
        // A click on the pet, which is also what its bubble and its own menu item call.
        reset()
        w.bunny.handleClick()
        XCTAssertEqual(w.ghost.windowModel.chatAgentID, bunnyID)
        XCTAssertTrue(selected.contains("selected"), "the click selects the agent")
        XCTAssertEqual(w.ghost.windowModel.section, .chat)
        // The bubble click that opens a section reaches agent 1's window too.
        reset()
        w.bunny.handleBadgeClick()
        XCTAssertEqual(w.ghost.windowModel.chatAgentID, bunnyID)
        // A notification about Bunny's chat.
        reset()
        w.bunny.openNotification("n1")
        XCTAssertEqual(w.ghost.windowModel.chatAgentID, bunnyID)
        XCTAssertEqual(w.ghost.windowModel.section, .notifications)
        XCTAssertEqual(w.ghost.windowModel.focusNotification, "n1")
        XCTAssertTrue(selected.contains("selected"))
        XCTAssertFalse(w.bunny.hasBuiltWindow, "no path built a window for Bunny")
    }

    func testTheWindowsInputFollowsTheSelectedPet() throws {
        let w = wire()
        defer { w.ghost.closeWindow() }
        w.ghost.showWindow(.chat)
        spin(0.3)
        w.ghost.windowModel.open(pet: bunnyID)
        spin(0.3)
        let panel = w.ghost.window
        w.ghostChat.attachedSelection = nil
        panel.revealFind()
        XCTAssertTrue(w.bunnyChat.findOpen, "find opens in the chat on screen")
        XCTAssertFalse(w.ghostChat.findOpen)
    }

    func testBackOnAPetsChatTheSameMessageIsAtTheTop() throws {
        let w = wire()
        defer { w.ghost.closeWindow() }
        let session = w.bunnySession
        for i in 0..<200 {
            session.items.append(.init(kind: .user("Question \(i)")))
            session.items.append(.init(kind: .assistant((0..<(2 + i % 5)).map { "Line \($0) of answer \(i)." }.joined(separator: "\n\n"))))
        }
        w.ghost.windowModel.open(pet: bunnyID)
        w.ghost.showWindow(.chat)
        spin(2)
        let panel = w.ghost.window
        // The sidebar's list is a scroll view too; the transcript is the widest one.
        func scrollViews(_ view: NSView?) -> [NSScrollView] {
            guard let view else { return [] }
            return (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(panel.contentView).max { $0.frame.width < $1.frame.width })
        let atTheEnd = ChatView.topRowForTesting
        for _ in 0..<40 {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 400, wheel2: 0, wheel3: 0),
                  let event = NSEvent(cgEvent: cg) else { break }
            scroll.scrollWheel(with: event)
            spin(0.04)
        }
        spin(1)
        let before = try XCTUnwrap(ChatView.topRowForTesting, "no top row")
        XCTAssertNotEqual(before, atTheEnd, "the test did not scroll up")
        w.ghost.windowModel.open(pet: AgentOwner.defaultID)
        spin(1)
        w.ghost.windowModel.open(pet: bunnyID)
        spin(3)
        XCTAssertEqual(ChatView.topRowForTesting, before)
    }
}
