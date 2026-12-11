import XCTest
@testable import IronPet
@testable import IronPetCore

/// A dashboard's change buttons go through the same APIs the native views call, so the native views see the change.
@MainActor
final class DashboardWriteAPITests: XCTestCase {
    func testButtonsChangeWhatTheNativeViewsShow() async throws {
        let signals = SignalStore()
        let notifications = NotificationStore(database: APITestSupport.memoryDatabase())
        let sessions = SessionStore()
        let api = APITestSupport.makeAPI(signals: signals, notifications: notifications, sessions: sessions)
        signals.add(Signal(id: "a1", title: "PR 1", subtitle: "you/repo", url: nil, label: "CI failed", symbol: "xmark", mood: .failed, ask: nil), notify: false)
        let note = try XCTUnwrap(notifications.add(NotificationDraft(source: "mail", type: .reminder, title: "Reply", description: "", links: [])))
        sessions.apply(HookEvent(source: .claude, name: "UserPromptSubmit", payload: ["session_id": "s1", "prompt": "Fix"], origin: SessionOrigin(workspace: "/w/app")))
        sessions.apply(HookEvent(source: .claude, name: "Stop", payload: ["session_id": "s1"], origin: SessionOrigin(workspace: "/w/app")))
        var focused: [String] = []
        api.agents.focusHandler = { focused.append($0.id) }
        let session = try XCTUnwrap(api.agents.list().first?.id)

        let script = """
            export default class extends Dashboard {
              render() { return Column([
                Button({ label: "Alert", onClick: () => { ironpet.alertDismiss("a1"); } }),
                Button({ label: "Add", onClick: () => {
                  const item = ironpet.inboxAdd({ title: "Call Sam", labels: ["work"] });
                  ironpet.inboxEdit(item.id, { notes: "About the venue" });
                  ironpet.inboxEdit(item.id, { title: "Call Sam today", due: "2026-12-24" });
                } }),
                Button({ label: "Read", onClick: () => { ironpet.notificationRead("\(note.id)"); } }),
                Button({ label: "Agent", onClick: () => { ironpet.agentFocus("\(session)"); ironpet.agentAcknowledge("\(session)"); } }),
              ]); }
            }
            """
        let dashboards = api.dashboards
        _ = try dashboards.create(CreateDashboardRequest(id: "board", title: "Board", capabilities: .init(write: ["alerts", "inbox", "notifications", "agents"]), script: script))
        try dashboards.approve("board")
        let view = try await dashboards.view("board", session: DashboardsAPI.remoteSession)
        let buttons = try XCTUnwrap(view.root?.children)
        XCTAssertEqual(buttons.compactMap(\.label), ["Alert", "Add", "Read", "Agent"])
        for button in buttons {
            let result = try await dashboards.click(DashboardClickRequest(id: "board", handler: try XCTUnwrap(button.action)), session: DashboardsAPI.remoteSession)
            XCTAssertNil(result.error, button.label ?? "")
        }

        XCTAssertTrue(api.alerts.list().isEmpty)
        let item = try XCTUnwrap(api.tasks.suggestions.first)
        XCTAssertEqual(api.tasks.suggestions.count, 1)
        XCTAssertEqual(item.title, "Call Sam today")
        XCTAssertEqual(item.notes, "About the venue")
        XCTAssertEqual(item.due, "2026-12-24")
        XCTAssertEqual(item.labels, ["work"], "an edit that names no labels keeps them")
        XCTAssertEqual(notifications.unreadCount, 0)
        XCTAssertEqual(focused, [session])
        XCTAssertEqual(try api.agents.get(session).status, .idle)
        dashboards.close("board")
    }
}
