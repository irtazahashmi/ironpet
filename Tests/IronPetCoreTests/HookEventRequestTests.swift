import XCTest
@testable import IronPetCore

/// The hook script's request becomes the same event on the Mac app and on a host, and a session's iTerm id becomes the AppleScript that selects it.
@MainActor
final class HookEventRequestTests: XCTestCase {
    private func request(_ headers: [String: String], body: String = #"{"session_id":"s1","tool_name":"Bash"}"#) -> HTTPRequest {
        HTTPRequest(method: "POST", path: "/event", headers: headers, body: Data(body.utf8))
    }

    func testTheHeadersBecomeTheEventAndItsOrigin() async throws {
        let event = try XCTUnwrap(HookEvent(request: request([
            "x-ironpet-source": "claude", "x-ironpet-event": "PreToolUse", "x-ironpet-cwd": "/tmp/p", "x-ironpet-term-program": "iTerm.app",
            "x-ironpet-iterm-session": "w0t0p0:ABC-1", "x-ironpet-pid": "42", "x-ironpet-cmux-workspace": "w1", "x-ironpet-agent": "2"])))
        XCTAssertEqual(event.source, .claude)
        XCTAssertEqual(event.name, "PreToolUse")
        XCTAssertEqual(event.payload["tool_name"] as? String, "Bash")
        XCTAssertEqual(event.origin.workspace, "/tmp/p")
        XCTAssertEqual(event.origin.itermSessionID, "w0t0p0:ABC-1")
        XCTAssertEqual(event.origin.pid, 42)
        XCTAssertEqual(event.origin.cmuxWorkspaceID, "w1")
        XCTAssertEqual(event.agentId, "2")
    }

    func testAMissingSourceOrEventIsRefused() async {
        XCTAssertNil(HookEvent(request: request(["x-ironpet-event": "Stop"])))
        XCTAssertNil(HookEvent(request: request(["x-ironpet-source": "nobody", "x-ironpet-event": "Stop"])))
        XCTAssertNil(HookEvent(request: request(["x-ironpet-source": "claude", "x-ironpet-event": ""])))
    }

    func testTheCursorReplayAndTrackingOffAreDropped() async throws {
        let store = SessionStore()
        let replay = HookEvent(source: .claude, name: "PreToolUse", payload: ["session_id": "a", "cursor_version": "1"], origin: SessionOrigin())
        store.ingest(replay, trackAgents: true)
        XCTAssertTrue(store.sessions.isEmpty)
        let plain = HookEvent(source: .claude, name: "PreToolUse", payload: ["session_id": "a"], origin: SessionOrigin())
        store.ingest(plain, trackAgents: false)
        XCTAssertTrue(store.sessions.isEmpty)
        store.ingest(plain, trackAgents: true)
        XCTAssertEqual(store.sessions["claude:a"]?.status, .running)
    }

    func testTheITermSessionIsSelectedByItsUUIDOnly() async {
        let script = SourceJumper.itermScript(#"w0t1p0:9A8B-77"; do shell script "x"#)
        XCTAssertTrue(script.contains(#"if id of s is "9A8B-77doshellscriptx" then"#), script)
        XCTAssertFalse(script.contains("do shell script"))
    }

    func testTheITermTargetFocusesTheSessionAndRaisesTheApp() async {
        var focused: [String] = [], raised = 0
        let effects = SourceJumper.Effects(openURL: { _ in false }, run: { _, _ in false }, activate: { _, _ in }, findExecutable: { _, _ in nil },
                                           focusITerm: { focused.append($0); return true }, raiseITerm: { raised += 1 })
        SourceJumper.open(Editors.iterm, folder: "/tmp/p", itermSession: "w0t0p0:ABC", effects: effects)
        XCTAssertEqual(focused, ["w0t0p0:ABC"])
        XCTAssertEqual(raised, 1)
    }
}
