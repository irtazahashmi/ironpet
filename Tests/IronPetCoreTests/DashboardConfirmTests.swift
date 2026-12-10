import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `await ironpet.confirm(text)` and `Sheet({ title, open, onClose, children })`.
@MainActor
final class DashboardConfirmTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-confirm-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAPI() -> DashboardsAPI {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.host = DashboardRuntime.Host()
        api.minTimerMilliseconds = 50
        return api
    }

    private func wait(_ seconds: TimeInterval = 3, until condition: () async -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !(await condition()), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func nodes(_ node: DashboardNode) -> [DashboardNode] { [node] + (node.children ?? []).flatMap(nodes) }

    private func handler(_ view: RemoteDashboardView, label: String) throws -> String {
        let root = try XCTUnwrap(view.root, view.error ?? "no view")
        return try XCTUnwrap(nodes(root).first { ($0.label ?? $0.text) == label && $0.action != nil }?.action, "no \(label)")
    }

    private let objectScript = """
        export default {
          view(ctx) {
            return Column([Button({ label: "Delete", onClick: async () => {
              if (await ironpet.confirm("Delete it?")) ironpet.setData({ deleted: true });
            } })]);
          }
        };
        """

    // MARK: Sheet

    func testASheetBuildsANodeOnlyWhileOpen() async throws {
        let script = """
            export default function (ctx) {
              return Column([
                Sheet({ title: "Detail", open: ctx.data.open === true, onClose: () => ironpet.setData({ open: false }), children: [Text("Inside")] }),
                Text("Outside"),
              ]);
            }
            """
        let closed = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host())
        XCTAssertEqual(closed.root.children?.map(\.type), ["text"])
        let open = try await DashboardRuntime.render(script: script, data: ["open": true], allowed: [], host: DashboardRuntime.Host())
        let sheet = try XCTUnwrap(open.root.children?.first)
        XCTAssertEqual(sheet.type, "sheet")
        XCTAssertEqual(sheet.text, "Detail")
        XCTAssertNotNil(sheet.action)
        XCTAssertEqual(sheet.children?.first?.text, "Inside")
    }

    func testAClassDashboardOpensASheetOnARowAndOnCloseRemovesIt() async throws {
        let api = makeAPI()
        let script = """
            export default class extends Dashboard {
              init() { this.editing = null; }
              render() {
                return Column([
                  List([{ title: "Alpha", onClick: (cx) => { this.editing = "a"; cx.notify(); } }]),
                  Sheet({ title: "Edit", open: !!this.editing, onClose: (cx) => { this.editing = null; cx.notify(); },
                          children: [Text("Detail " + this.editing)] }),
                ]);
              }
            }
            """
        let made = try api.create(CreateDashboardRequest(title: "Sheets", script: script))
        var view = try await api.view(made.id)
        XCTAssertNil(nodes(try XCTUnwrap(view.root)).first { $0.type == "sheet" })
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: try handler(view, label: "Alpha")))
        view = try await api.view(made.id)
        let sheet = try XCTUnwrap(nodes(try XCTUnwrap(view.root)).first { $0.type == "sheet" })
        XCTAssertEqual(sheet.children?.first?.text, "Detail a")
        let closed = try await api.click(DashboardClickRequest(id: made.id, handler: try XCTUnwrap(sheet.action)))
        XCTAssertNil(closed.error)
        view = try await api.view(made.id)
        XCTAssertNil(nodes(try XCTUnwrap(view.root)).first { $0.type == "sheet" })
        api.close(made.id)
    }

    // MARK: Confirm in a handler

    func testDecliningAConfirmChangesNothingAndAcceptingRunsTheHandlerRest() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Del", script: objectScript))
        for (answer, deleted) in [(false, false), (true, true)] {
            let view = try await api.view(made.id)
            let name = try handler(view, label: "Delete")
            let click = Task { try await api.click(DashboardClickRequest(id: made.id, handler: name)) }
            await wait { api.pendingConfirm(made.id) != nil }
            let question = try XCTUnwrap(api.pendingConfirm(made.id))
            XCTAssertEqual(question.text, "Delete it?")
            XCTAssertTrue(api.answer(DashboardAnswerRequest(id: made.id, confirm: question.id, yes: answer)))
            let result = try await click.value
            XCTAssertNil(result.error)
            XCTAssertEqual(api.store.data(made.id)["deleted"] as? Bool ?? false, deleted)
            let after = try await api.view(made.id)
            XCTAssertNil(after.confirm)
        }
    }

    func testASecondAnswerToTheSameQuestionIsRefused() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Del", script: objectScript))
        let name = try handler(try await api.view(made.id), label: "Delete")
        let click = Task { try await api.click(DashboardClickRequest(id: made.id, handler: name)) }
        await wait { api.pendingConfirm(made.id) != nil }
        let question = try XCTUnwrap(api.pendingConfirm(made.id))
        XCTAssertFalse(api.answer(DashboardAnswerRequest(id: made.id, confirm: "other", yes: true)))
        XCTAssertTrue(api.answer(DashboardAnswerRequest(id: made.id, confirm: question.id, yes: false)))
        XCTAssertFalse(api.answer(DashboardAnswerRequest(id: made.id, confirm: question.id, yes: true)))
        _ = try await click.value
    }

    func testClosingTheDashboardWhileAnObjectClickWaitsResolvesFalse() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Del", script: objectScript))
        let name = try handler(try await api.view(made.id), label: "Delete")
        let click = Task { try await api.click(DashboardClickRequest(id: made.id, handler: name)) }
        await wait { api.pendingConfirm(made.id) != nil }
        api.close(made.id)
        let result = try await click.value
        XCTAssertNil(result.error)
        XCTAssertNil(api.store.data(made.id)["deleted"])
    }

    func testAViewThatAsksToConfirmFails() async throws {
        let script = "export default function () { ironpet.confirm('Now?'); return Column([]); }"
        do {
            _ = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host(confirm: { _ in true }))
            XCTFail("a view must not wait for a person")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not while the view is drawn"), error.localizedDescription)
        }
    }

    func testTheTimeAPersonTakesIsNotTheScriptsTime() async throws {
        let host = DashboardRuntime.Host(confirm: { _ in Thread.sleep(forTimeInterval: 1.2); return true })
        let clicked = try await DashboardRuntime.click(script: objectScript, data: [:], allowed: [], host: host, handler: "h0", deadline: 0.8)
        XCTAssertEqual(clicked.patch["deleted"] as? Bool, true)
    }

    // MARK: Confirm in a class dashboard

    private let classScript = """
        export default class extends Dashboard {
          init() { this.log = "none"; }
          render() {
            return Column([
              Text(this.log),
              Button({ label: "Run", onClick: (cx) => { cx.spawn(async (cx) => {
                this.log = (await ironpet.confirm("Go on?")) ? "yes" : "no";
                cx.notify();
              }); } }),
            ]);
          }
        }
        """

    func testConfirmInsideSpawnResolvesWithTheAnswer() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Spawn", script: classScript))
        var view = try await api.view(made.id)
        let click = Task { try await api.click(DashboardClickRequest(id: made.id, handler: try handler(view, label: "Run"))) }
        await wait { api.pendingConfirm(made.id) != nil }
        view = try await api.view(made.id)
        let question = try XCTUnwrap(view.confirm)
        XCTAssertNotNil(view.root, "the last view shows beside the question")
        XCTAssertTrue(api.answer(DashboardAnswerRequest(id: made.id, confirm: question.id, yes: true)))
        _ = try await click.value
        await wait { (try? await api.view(made.id))?.root.map { self.nodes($0).contains { $0.text == "yes" } } ?? false }
        let final = try await api.view(made.id)
        XCTAssertTrue(nodes(try XCTUnwrap(final.root)).contains { $0.text == "yes" })
        api.close(made.id)
    }

    func testClosingAnInstanceWithAPendingConfirmResolvesFalseAndHangsNothing() async throws {
        let instance = DashboardInstance(script: classScript, allowed: [], host: DashboardRuntime.Host())
        try await instance.start(data: [:])
        let drawn = try await instance.render(data: [:])
        let name = try XCTUnwrap(nodes(drawn.root).first { $0.label == "Run" }?.action)
        let clicked = expectation(description: "the click finishes")
        Task {
            _ = try? await instance.click(handler: name)
            clicked.fulfill()
        }
        await wait { instance.pendingConfirm != nil }
        XCTAssertEqual(instance.pendingConfirm?.text, "Go on?")
        let queued = expectation(description: "a render queued behind the question is cancelled")
        Task {
            _ = try? await instance.render(data: [:])
            queued.fulfill()
        }
        try? await Task.sleep(for: .milliseconds(100))
        instance.close()
        await fulfillment(of: [clicked, queued], timeout: 3)
        XCTAssertNil(instance.pendingConfirm)
    }
}
