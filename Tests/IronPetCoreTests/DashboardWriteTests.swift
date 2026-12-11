import XCTest
@testable import IronPetKit
@testable import IronPetCore

@MainActor
final class DashboardWriteTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-writes-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class Recorder: @unchecked Sendable {
        var changes: [String] = []
    }

    private func host(_ recorder: Recorder) -> DashboardRuntime.Host {
        DashboardRuntime.Host(change: { op, id, fields in
            let keys = fields.keys.sorted().joined(separator: ",")
            recorder.changes.append("\(op):\(id):\(keys)")
            return op == "inboxAdd" ? ["id": "new1", "title": fields["title"] as? String ?? ""] : true
        })
    }

    private func click(_ call: String, allowed: Set<String>, recorder: Recorder) async throws -> DashboardRuntime.Clicked {
        let script = "export default { view() { return Column([Button({ label: 'Go', onClick: () => { \(call); } })]); } };"
        return try await DashboardRuntime.click(script: script, data: [:], allowed: allowed, host: host(recorder), handler: "h0")
    }

    private let calls: [(call: String, area: String, recorded: String)] = [
        ("ironpet.alertDismiss('a1')", "alerts", "alertDismiss:a1:"),
        ("ironpet.inboxAdd({ title: '  Call Sam  ' })", "inbox", "inboxAdd::title"),
        ("ironpet.inboxEdit('i1', { title: 'Call Sam today' })", "inbox", "inboxEdit:i1:title"),
        ("ironpet.notificationRead('n1')", "notifications", "notificationRead:n1:"),
        ("ironpet.agentFocus('s1')", "agents", "agentFocus:s1:"),
        ("ironpet.agentAcknowledge('s1')", "agents", "agentAcknowledge:s1:"),
    ]

    // S1, S2, S4: each call reaches the host with its own token.
    func testEachChangeReachesTheHostWithItsToken() async throws {
        for entry in calls {
            let recorder = Recorder()
            _ = try await click(entry.call, allowed: ["write:\(entry.area)"], recorder: recorder)
            XCTAssertEqual(recorder.changes, [entry.recorded], entry.call)
        }
    }

    // S3: without its token the call fails with the capability error and nothing changes. Another write token does not help.
    func testAChangeWithoutItsTokenFailsAndChangesNothing() async throws {
        for entry in calls {
            for allowed in [Set<String>(), Set(["write:other", "read:inbox", "read:alerts", "read:agents", "read:notifications"])] {
                let recorder = Recorder()
                do {
                    _ = try await click(entry.call, allowed: allowed, recorder: recorder)
                    XCTFail("\(entry.call) must need write:\(entry.area)")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("it is not approved"), "\(entry.call): \(error)")
                }
                XCTAssertEqual(recorder.changes, [], entry.call)
            }
        }
    }

    func testOneWriteTokenDoesNotAllowTheOthers() async throws {
        let recorder = Recorder()
        for entry in calls where entry.area != "alerts" {
            do {
                _ = try await click(entry.call, allowed: ["write:alerts"], recorder: recorder)
                XCTFail("\(entry.call) must not run with write:alerts")
            } catch {}
        }
        XCTAssertEqual(recorder.changes, [])
    }

    func testAViewCannotChangeAnything() async throws {
        for entry in calls {
            let recorder = Recorder()
            let script = "export default { view() { \(entry.call); return Column([]); } };"
            do {
                _ = try await DashboardRuntime.render(script: script, data: [:], allowed: ["write:\(entry.area)"], host: host(recorder))
                XCTFail("a view must not run \(entry.call)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("only when the user clicks"), "\(error)")
            }
            XCTAssertEqual(recorder.changes, [], entry.call)
        }
    }

    func testTheInboxFieldsAreChecked() async throws {
        let bad = ["ironpet.inboxAdd({})", "ironpet.inboxAdd({ title: '   ' })", "ironpet.inboxAdd({ title: 3 })", "ironpet.inboxAdd({ title: 'x', owner: 'me' })",
                   "ironpet.inboxEdit('i1', { labels: 'a' })", "ironpet.inboxEdit('', { title: 'x' })", "ironpet.alertDismiss('')", "ironpet.agentFocus()"]
        for call in bad {
            let recorder = Recorder()
            do {
                _ = try await click(call, allowed: ["write:inbox", "write:alerts", "write:agents"], recorder: recorder)
                XCTFail("\(call) must fail")
            } catch {}
            XCTAssertEqual(recorder.changes, [], call)
        }
    }

    func testAnAddGivesTheScriptTheNewItemAndTheHostGetsATrimmedTitle() async throws {
        nonisolated(unsafe) var titles: [String] = []
        let host = DashboardRuntime.Host(change: { op, _, fields in
            titles.append(fields["title"] as? String ?? "")
            return ["id": "new1", "title": fields["title"] as? String ?? ""]
        })
        let script = """
            export default { view(ctx) { return Column([Text(ctx.data.last || ""), Button({ label: "Go", onClick: () => {
              const item = ironpet.inboxAdd({ title: "  Call Sam  " });
              ironpet.inboxEdit(item.id, { title: "Call Sam today" });
              ironpet.setData({ last: item.id });
            } })]); } };
            """
        let out = try await DashboardRuntime.click(script: script, data: [:], allowed: ["write:inbox"], host: host, handler: "h0")
        XCTAssertEqual(titles, ["Call Sam", "Call Sam today"])
        XCTAssertEqual(out.patch["last"] as? String, "new1")
    }

    func testTheCapabilityIsKnownAndHasItsOwnToken() throws {
        let capabilities = DashboardCapabilities(write: ["alerts", "inbox", "notifications", "agents"])
        XCTAssertEqual(capabilities.tokens, ["write:alerts", "write:inbox", "write:notifications", "write:agents"])
        let manifest = DashboardManifest(title: "Board", capabilities: capabilities)
        XCTAssertNil(DashboardValidator.problem(manifest: manifest, script: "export default { view() { return Column([]); } };"))
        let unknown = DashboardManifest(title: "Board", capabilities: .init(write: ["agentz"]))
        XCTAssertNotNil(DashboardValidator.problem(manifest: unknown, script: ""))
        XCTAssertEqual(capabilities.rows(newTokens: []).first { $0.kind == "write" }?.detail, "Changes alerts, inbox, notifications, agents.")
    }

    // S1, S2, S4, S5: a click through the dashboards API, from the Mac window and from the phone, reaches the same sources.
    func testAClickOnEitherSessionChangesTheSamePetData() async throws {
        let recorder = Recorder()
        let sources = DashboardsAPI.Sources(change: { op, id, fields in
            recorder.changes.append("\(op):\(id)")
            return op == "inboxAdd" ? ["id": "new1"] : true
        })
        let store = DashboardStore(paths: DashboardPaths(root: root), watch: false)
        let api = DashboardsAPI(store: store, sources: sources)
        let object = """
            export default { view() { return Column([Button({ label: "Dismiss", onClick: () => { ironpet.alertDismiss("a1"); } })]); } };
            """
        let cls = """
            export default class extends Dashboard {
              render() { return Column([Button({ label: "Focus", onClick: (cx) => { ironpet.agentFocus("s1"); cx.notify(); } })]); }
            }
            """
        for (id, script, area) in [("object", object, "alerts"), ("klass", cls, "agents")] {
            _ = try api.create(CreateDashboardRequest(id: id, title: id, capabilities: .init(write: [area]), script: script))
            try api.approve(id)
            for session in [DashboardsAPI.macSession, DashboardsAPI.remoteSession] {
                let view = try await api.view(id, session: session)
                let handler = try XCTUnwrap(view.root?.children?.first?.action, view.error ?? "no button")
                let result = try await api.click(DashboardClickRequest(id: id, handler: handler), session: session)
                XCTAssertNil(result.error, "\(id) \(session)")
            }
            api.close(id)
        }
        XCTAssertEqual(recorder.changes, ["alertDismiss:a1", "alertDismiss:a1", "agentFocus:s1", "agentFocus:s1"])
    }

    func testAnUnapprovedDashboardChangesNothingThroughTheAPI() async throws {
        let recorder = Recorder()
        let store = DashboardStore(paths: DashboardPaths(root: root), watch: false)
        let api = DashboardsAPI(store: store, sources: .init(change: { op, id, _ in recorder.changes.append("\(op):\(id)"); return true }))
        let script = "export default { view() { return Column([Button({ label: 'Read', onClick: () => { ironpet.notificationRead('n1'); } })]); } };"
        _ = try api.create(CreateDashboardRequest(id: "board", title: "Board", capabilities: .init(write: ["notifications"]), script: script))
        let view = try await api.view("board")
        let handler = try XCTUnwrap(view.root?.children?.first?.action)
        let result = try await api.click(DashboardClickRequest(id: "board", handler: handler))
        XCTAssertNotNil(result.error)
        XCTAssertEqual(recorder.changes, [])
    }
}
