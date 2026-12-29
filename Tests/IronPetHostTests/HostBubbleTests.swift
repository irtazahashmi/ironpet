import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The bubbles the host raises, and the approvals that wait for them. They are built in `BubbleBuilders`, as the Swift app's are.
@MainActor
final class HostBubbleTests: XCTestCase {
    private func request(_ title: String = "press Return in Notes") -> DesktopApproval {
        DesktopApproval(title: title, detail: "The agent asked to send the note.")
    }

    /// Asks in a task and returns it, after the bubble has shown.
    private func ask(_ approvals: DesktopApprovals, _ request: DesktopApproval, store: BubbleStore) async -> Task<Bool, Never> {
        let task = Task { await approvals.ask(request) }
        for _ in 0..<100 where store.bubbles.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        return task
    }

    func testADesktopApprovalWaitsForAllow() async {
        let store = BubbleStore()
        let approvals = HostApp.makeDesktopApprovals(on: store, timeout: 5)
        let request = request()
        let task = await ask(approvals, request, store: store)
        XCTAssertEqual(store.bubbles.first?.id, BubbleBuilders.desktopApprovalID(request))
        XCTAssertEqual(store.bubbles.first?.actions.map(\.title), ["Approve", "Reject"])
        XCTAssertEqual(store.bubbles.first?.macOnly, true)
        try? store.actions.runAction(bubble: BubbleBuilders.desktopApprovalID(request), action: "button:0")
        let allowed = await task.value
        XCTAssertTrue(allowed)
        XCTAssertTrue(store.bubbles.isEmpty, "the bubble goes once it is answered")
    }

    func testADesktopApprovalDeclinesOnReject() async {
        let store = BubbleStore()
        let approvals = HostApp.makeDesktopApprovals(on: store, timeout: 5)
        let request = request()
        let task = await ask(approvals, request, store: store)
        try? store.actions.runAction(bubble: BubbleBuilders.desktopApprovalID(request), action: "button:1")
        let allowed = await task.value
        XCTAssertFalse(allowed)
        XCTAssertTrue(store.bubbles.isEmpty)
    }

    func testADesktopApprovalWithNoAnswerDeclinesAtTheTimeoutAndTheBubbleGoes() async {
        let store = BubbleStore()
        // The timeout is the clock: a short one stands for the 120 s the host uses.
        let approvals = HostApp.makeDesktopApprovals(on: store, timeout: 0.2)
        let started = Date()
        let task = await ask(approvals, request(), store: store)
        XCTAssertFalse(store.bubbles.isEmpty, "the call waits instead of being declined at once")
        let allowed = await task.value
        XCTAssertFalse(allowed)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.2)
        for _ in 0..<100 where !store.bubbles.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(store.bubbles.isEmpty)
        XCTAssertEqual(HostApp.approvalTimeout, 120)
    }

    func testAnAutomationNoticeBecomesTheBubbleTheMacShows() {
        var ran = 0
        let notice = AutomationNotice(id: "automation:a1", symbol: "bell", tint: .warn, title: "Watch the PR needs approval", body: "every 10 minutes",
                                      buttons: [.init(title: "Approve", primary: true) { ran += 1 }, .init(title: "Reject", destructive: true) {}], macOnly: true)
        let draft = BubbleBuilders.automationBubble(notice, dismiss: {}, open: nil)
        XCTAssertEqual(draft.bubble.id, "automation:a1")
        XCTAssertEqual(draft.bubble.actions.map(\.id), ["button:0", "button:1"])
        XCTAssertEqual(draft.bubble.actions.map(\.title), ["Approve", "Reject"])
        draft.handlers.actions["button:0"]?()
        XCTAssertEqual(ran, 1)
    }

    func testABackgroundPermissionKeepsTheAgentsOptions() {
        let options = [PermissionOption(id: "allow-once", name: "Allow", kind: "allow_once"), PermissionOption(id: "reject-once", name: "Deny", kind: "reject_once")]
        let request = BackgroundPermissions.Request(id: UUID(), owner: "job-1", source: "Job \"Fix\"", tool: "Bash", title: "run ls", detail: "ls", options: options, date: Date())
        var answers: [String] = []
        let draft = BubbleBuilders.backgroundPermissionBubble(request, answer: { answers.append($0) }, openChat: {})
        XCTAssertEqual(draft.bubble.id, BubbleBuilders.approvalID(request.id))
        XCTAssertEqual(draft.bubble.actions.map(\.id), ["option:allow-once", "option:reject-once"])
        XCTAssertEqual(draft.bubble.title, "Job \"Fix\" wants to: run ls")
        draft.handlers.actions["option:reject-once"]?()
        XCTAssertEqual(answers, ["reject-once"])
    }

    func testAChatApprovalOnTheServerHasNoOpenChatButton() {
        let id = UUID()
        let server = BubbleBuilders.approvalBubble(id: id, heading: "Ghost wants to: run ls", detail: "ls", decide: { _ in }, openChat: {}, open: nil, offersChat: false)
        let mac = BubbleBuilders.approvalBubble(id: id, heading: "Ghost wants to: run ls", detail: "ls", decide: { _ in }, openChat: {}, open: nil)
        XCTAssertEqual(server.bubble.actions.map(\.id), ["allow", "deny"])
        XCTAssertEqual(mac.bubble.actions.map(\.id), ["allow", "deny", "open-chat"])
        XCTAssertEqual(server.bubble.id, mac.bubble.id)
    }

    func testAnAlertBubbleIsQuietWhenDone() {
        let done = Signal(id: "s1", title: "Build passed", subtitle: "ironpet", url: nil, label: "CI", symbol: "checkmark", mood: .done)
        let failed = Signal(id: "s2", title: "Build failed", subtitle: "ironpet", url: nil, label: "CI", symbol: "xmark", mood: .failed)
        XCTAssertEqual(BubbleBuilders.signalBubble(done).bubble.id, "signal:s1")
        XCTAssertEqual(BubbleBuilders.signalBubble(done).bubble.tint, .green)
        XCTAssertEqual(BubbleBuilders.signalBubble(failed).bubble.tint, .red)
    }

    func testTheRefusedRequestsBubbleHasAFixedId() {
        XCTAssertEqual(BubbleBuilders.remoteBlockedBubble().bubble.id, "remote:blocked")
    }
}
