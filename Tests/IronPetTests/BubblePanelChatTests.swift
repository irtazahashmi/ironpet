import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The bubble stack while the ironpet window is open (#1294).
@MainActor
final class BubblePanelChatTests: XCTestCase {
    private let card = UUID()

    private func make(_ ids: [String], agent: String? = nil) -> (BubblePanel, BubbleStore) {
        let store = BubbleStore()
        let bubbles = BubblePanel(store: store, keepOnTop: false)
        for id in ids {
            store.show(BubbleDraft(id: id, symbol: "bell", tint: .accent, title: "Water the plants", agentID: agent))
        }
        bubbles.follow(CGRect(x: 400, y: 200, width: 100, height: 100))
        // XCTest keeps the test case until the run ends. A listed bubble keeps the panel's sweep job running, so empty the store.
        addTeardownBlock { @MainActor in
            store.bubbles.map(\.id).forEach { store.dismiss($0) }
            bubbles.openChat = nil
            bubbles.avoid = nil
            bubbles.panel.orderOut(nil)
        }
        return (bubbles, store)
    }

    /// A chat window over a fresh harness. It leaves nothing alive: a window that outlives its test keeps the chat view model, whose
    /// tickers read on the main thread while a later test watches it (see `RemoteAutomationRepliesTests.pollTwenty`).
    private func openChatWindow() -> IronPetPanel {
        let harness = ChatHarness()
        let panel = IronPetPanel.chat(harness)
        panel.setFrame(CGRect(x: 100, y: 100, width: 800, height: 600), display: false)
        addTeardownBlock { @MainActor in
            panel.orderOut(nil)
            panel.close()
            panel.contentViewController = nil
            withExtendedLifetime(harness) {}
        }
        return panel
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(400)) }

    /// S6: with the window open on Agents (or any other section) no chat is the open chat, so an automation bubble is listed and shown.
    func testAnAutomationBubbleShowsWhileTheWindowShowsAgents() async throws {
        let (bubbles, _) = make(["automation:water"])
        defer { bubbles.panel.orderOut(nil) }
        try await settle()
        XCTAssertNil(bubbles.openChat)
        XCTAssertEqual(bubbles.shownIDs, ["automation:water"])
        XCTAssertTrue(bubbles.panel.isVisible)
    }

    /// S6 and S7: an open chat leaves out its own bubbles and keeps the others in the stack.
    func testTheOpenChatHidesOnlyTheBubblesThatRepeatIt() async throws {
        let (bubbles, store) = make(["chat", "say", "automation:water", BubbleBuilders.approvalID(card)])
        defer { bubbles.panel.orderOut(nil) }
        bubbles.openChat = OpenChat(agentID: AgentOwner.defaultID, approvals: [card])
        try await settle()
        XCTAssertEqual(bubbles.shownIDs, ["automation:water"])
        XCTAssertEqual(store.bubbles.count, 4, "hidden bubbles stay in the store")
        XCTAssertTrue(bubbles.panel.isVisible)
    }

    func testThePanelLeavesWhenEveryBubbleIsHidden() async throws {
        let (bubbles, _) = make(["chat"])
        defer { bubbles.panel.orderOut(nil) }
        try await settle()
        XCTAssertTrue(bubbles.panel.isVisible)
        bubbles.openChat = OpenChat(agentID: AgentOwner.defaultID)
        try await settle()
        XCTAssertEqual(bubbles.shownIDs, [])
        XCTAssertFalse(bubbles.panel.isVisible)
    }

    /// S8: closing the chat brings the hidden bubble back.
    func testClearingTheOpenChatListsTheBubbleAgain() async throws {
        let (bubbles, _) = make(["say"])
        defer { bubbles.panel.orderOut(nil) }
        bubbles.openChat = OpenChat(agentID: AgentOwner.defaultID)
        try await settle()
        XCTAssertEqual(bubbles.shownIDs, [])
        bubbles.openChat = nil
        try await settle()
        XCTAssertEqual(bubbles.shownIDs, ["say"])
        XCTAssertTrue(bubbles.panel.isVisible)
    }

    /// S9: a bubble that is not a meeting never lets the panel become key, so the chat keeps the keyboard.
    func testAPlainBubbleCannotTakeTheKeyboard() async throws {
        let (bubbles, _) = make(["automation:water"])
        defer { bubbles.panel.orderOut(nil) }
        try await settle()
        XCTAssertFalse(bubbles.panel.canBecomeKey)
        XCTAssertFalse(bubbles.panel.isKeyWindow)
    }

    /// S10: the stack leaves the default spot when the composer is there.
    func testTheStackMovesOffTheComposer() async throws {
        let (bubbles, _) = make(["automation:water"])
        defer { bubbles.panel.orderOut(nil) }
        try await settle()
        let before = bubbles.panel.frame
        bubbles.avoid = before.insetBy(dx: 20, dy: 20)
        try await settle()
        XCTAssertFalse(bubbles.panel.frame.intersects(bubbles.avoid!))
        bubbles.avoid = nil
        try await settle()
        XCTAssertEqual(bubbles.panel.frame, before)
    }

    func testTheStackIsInFrontOfTheWindowWhenKeepOnTopIsOn() {
        let bubbles = BubblePanel(store: BubbleStore(), keepOnTop: true)
        XCTAssertGreaterThanOrEqual(bubbles.panel.level.rawValue, NSWindow.Level.floating.rawValue)
        let window = IronPetPanel(model: IronPetWindowModel(defaults: makeTestDefaults("bubble-panel-chat").defaults),
                                  session: nil, content: EmptyView())
        defer { window.contentViewController = nil }
        XCTAssertEqual(window.level, .normal)
    }

    /// S10: the window reports where its composer is, in screen coordinates and inside the window.
    func testTheWindowGivesTheComposersScreenFrame() async throws {
        let panel = openChatWindow()
        panel.orderFront(nil)
        try await settle()
        let frame = try XCTUnwrap(panel.composerScreenFrame)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertTrue(panel.frame.contains(frame), "\(frame) is not inside \(panel.frame)")
    }

    /// S9: with the chat open and its composer focused, a bubble that shows leaves the window key and the composer first responder.
    func testABubbleShownOverAnOpenChatLeavesTheComposerFocused() async throws {
        let panel = openChatWindow()
        panel.makeKeyAndOrderFront(nil)
        try await settle()
        panel.focusInput()
        try await settle()
        let responder = try XCTUnwrap(panel.firstResponder)
        // A test process is not the active app, so the window may not be key. What matters is that the bubble changes neither.
        let wasKey = panel.isKeyWindow
        let (bubbles, _) = make(["automation:water"])
        
        bubbles.openChat = OpenChat(agentID: AgentOwner.defaultID)
        bubbles.avoid = panel.composerScreenFrame
        try await settle()
        XCTAssertTrue(bubbles.panel.isVisible, "the automation bubble shows over the open chat")
        XCTAssertEqual(panel.isKeyWindow, wasKey, "the chat window's key state did not change")
        XCTAssertFalse(bubbles.panel.isKeyWindow)
        XCTAssertTrue(panel.firstResponder === responder, "the composer is still first responder")
    }
}
