import XCTest
@testable import IronPetKit
@testable import IronPetCore

@MainActor
final class DashboardTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboards-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A store over the same folder. A store opened after another one wrote sees what the first one queued, as a relaunch does after quit.
    private func makeStore() -> DashboardStore {
        BackgroundIO.waitForAll()
        return DashboardStore(paths: DashboardPaths(root: root), watch: false)
    }

    private func makeAPI(_ store: DashboardStore? = nil, sources: DashboardsAPI.Sources = .init(), host: DashboardRuntime.Host? = nil) -> DashboardsAPI {
        let api = DashboardsAPI(store: store ?? makeStore(), sources: sources)
        api.host = host ?? DashboardRuntime.Host()
        return api
    }

    private let countScript = """
        export default {
          view(ctx) { return Column([Stat({ label: "Inbox", value: String(ctx.data.count ?? 0) })]); }
        };
        """

    // MARK: Runtime

    func testViewBuildsNativeComponentsFromData() async throws {
        let script = """
            import { Column, Stat } from "ironpet";
            export default function (ctx) {
              return Column([
                Heading("Board"),
                Stat({ label: "Open", value: String(ctx.data.open), tone: "warn" }),
                List([{ title: "Fix", caption: "a", badge: "Failing", onClick: () => ironpet.setData({ clicked: true }) }]),
                Table({ columns: ["a"], rows: [[1], [2]] }),
                Chart({ kind: "bar", points: [1, 2, 3], labels: ["x", "y", "z"] }),
                Divider(),
              ]);
            }
            """
        let out = try await DashboardRuntime.render(script: script, data: ["open": 4], allowed: [], host: DashboardRuntime.Host())
        XCTAssertEqual(out.root.type, "column")
        let kids = try XCTUnwrap(out.root.children)
        XCTAssertEqual(kids.map(\.type), ["text", "stat", "list", "table", "chart", "divider"])
        XCTAssertEqual(kids[1].value, "4")
        XCTAssertEqual(kids[1].tone, "warn")
        XCTAssertEqual(kids[2].children?.first?.action, "h0")
        XCTAssertEqual(kids[3].rows, [["1"], ["2"]])
        XCTAssertEqual(kids[4].points, [1, 2, 3])
    }

    func testColumnAndRowEmitMaxWidthAndAlignSelfOnlyWhenValid() async throws {
        func render(_ options: String) async throws -> DashboardNode {
            let script = "export default function () { return Column([Row([Text(\"a\")], \(options))], \(options)); }"
            return try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host()).root
        }
        let good = try await render("{ maxWidth: 768, alignSelf: \"center\" }")
        XCTAssertEqual(good.maxWidth, 768)
        XCTAssertEqual(good.alignSelf, "center")
        XCTAssertEqual(good.children?.first?.maxWidth, 768)
        XCTAssertEqual(good.children?.first?.alignSelf, "center")
        for bad in ["0", "-5", "NaN", "Infinity", "\"768px\""] {
            let node = try await render("{ maxWidth: \(bad) }")
            XCTAssertNil(node.maxWidth, bad)
            XCTAssertEqual(node.children?.count, 1)
        }
        for bad in ["\"start\"", "3", "\"middle\""] {
            let node = try await render("{ alignSelf: \(bad) }")
            XCTAssertNil(node.alignSelf, bad)
        }
        let plain = try await render("{}")
        let json = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        XCTAssertFalse(json.contains("maxWidth") || json.contains("alignSelf"))
    }

    func testRowChildrenParseGrowAndSpacer() async throws {
        let script = """
            export default function () {
              return Row([
                Text("a"), Spacer(), Button({ label: "b", onClick: () => {} }),
                Text("fill", { grow: true }), Stat({ label: "s", value: "1", grow: false }), Stat({ label: "t", value: "2" }),
              ]);
            }
            """
        let out = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host())
        let kids = try XCTUnwrap(out.root.children)
        XCTAssertEqual(kids.map(\.type), ["text", "spacer", "button", "text", "stat", "stat"])
        XCTAssertEqual(kids.map(\.grow), [nil, nil, nil, true, false, nil])
    }

    func testMarkdownBuildsANodeInBothForms() async throws {
        let script = """
            export default function () {
              return Column([
                Markdown("# Notes\\n- one\\n- two\\n\\n`code`\\n\\n[site](https://ironpet.ai)"),
                Markdown({ text: "**bold**", grow: true }),
                Markdown(""), Markdown(), Markdown(5),
              ]);
            }
            """
        let out = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host())
        let kids = try XCTUnwrap(out.root.children)
        XCTAssertEqual(kids.map(\.type), Array(repeating: "markdown", count: 5))
        XCTAssertEqual(kids[0].text, "# Notes\n- one\n- two\n\n`code`\n\n[site](https://ironpet.ai)")
        XCTAssertEqual(kids[1].text, "**bold**")
        XCTAssertEqual(kids[1].grow, true)
        XCTAssertEqual(kids.dropFirst(2).map(\.text), ["", "", "5"])
    }

    func testWebBuildsANodeWithHTMLAndAnOptionalHeight() async throws {
        let script = """
            export default { view(ctx) {
              return Column([
                Web({ html: "<h1>Hi</h1><p>" + String(ctx.data.n) + "</p>" }),
                Web({ html: "<p>tall</p>", height: 240, grow: true }),
                Web("<i>plain</i>"),
                Web({ html: "x", height: -3 }), Web({}), Web(),
              ]);
            } };
            """
        let out = try await DashboardRuntime.render(script: script, data: ["n": 7], allowed: [], host: DashboardRuntime.Host())
        let kids = try XCTUnwrap(out.root.children)
        XCTAssertEqual(kids.map(\.type), Array(repeating: "web", count: 6))
        XCTAssertEqual(kids[0].html, "<h1>Hi</h1><p>7</p>")
        XCTAssertNil(kids[0].height)
        XCTAssertEqual(kids[1].height, 240)
        XCTAssertEqual(kids[1].grow, true)
        XCTAssertEqual(kids[2].html, "<i>plain</i>")
        XCTAssertNil(kids[3].height)
        XCTAssertEqual(kids.dropFirst(4).map(\.html), ["", ""])
    }

    func testThePetsComponentListDescribesWeb() {
        for phrase in ["Web({html, height?})", "no network", "600", "opens in the default browser", "--ironpet-font-size", "color-scheme", "one or a few Web"] {
            XCTAssertTrue(DashboardMCP.guide.contains(phrase), phrase)
        }
    }

    func testThePetsComponentListDescribesMarkdown() {
        XCTAssertTrue(DashboardMCP.guide.contains("Markdown(text)"))
    }

    func testThePetsComponentListDescribesGrowAndSpacerNotFit() {
        XCTAssertTrue(DashboardMCP.guide.contains("grow: true"))
        XCTAssertTrue(DashboardMCP.guide.contains("Spacer()"))
        XCTAssertTrue(DashboardMCP.guide.contains("CSS flexbox"))
        XCTAssertFalse(DashboardMCP.guide.contains("fit"))
    }

    func testAScriptWithoutADefaultExportIsRejected() async {
        XCTAssertNotNil(DashboardRuntime.check("const a = 1;"))
        XCTAssertNil(DashboardRuntime.check(countScript))
        XCTAssertNotNil(DashboardRuntime.check("export default 5;"))
        XCTAssertNotNil(DashboardRuntime.check("this is not javascript ((("))
    }

    func testScriptHasNoWayOutExceptTheHostApi() async throws {
        let script = """
            export default () => Column([Text([typeof fetch, typeof require, typeof process, typeof setTimeout, typeof std, typeof os].join(","))]);
            """
        let out = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host())
        XCTAssertEqual(out.root.children?.first?.text, "undefined,undefined,undefined,undefined,undefined,undefined")
    }

    func testARunawayScriptIsStopped() async {
        do {
            _ = try await DashboardRuntime.render(script: "export default () => { while (true) {} };", data: [:], allowed: [], host: DashboardRuntime.Host(), deadline: 0.3)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("too long"), "\(error)")
        }
    }

    // S3: until the user approves, the command does not run.
    /// #1377 S7: an approved command that is an absolute path with no file behind it answers with `<path> does not exist` and never starts.
    func testAMissingAbsoluteCommandSaysItDoesNotExist() async throws {
        let ran = Counter()
        let host = DashboardRuntime.Host(run: { _, _, _ in ran.value += 1; return CommandResult(code: 0, stdout: "ran") })
        let missing = "/Users/olduser/.ironpet/scripts/claude-usage.sh"
        let script = "export default { view() { const r = ironpet.run(\"\(missing)\", []); return Column([Text(String(r.error))]); } };"
        let out = try await DashboardRuntime.render(script: script, data: [:], allowed: ["run:\(missing)"], host: host)
        XCTAssertEqual(out.root.children?.first?.text, "\(missing) does not exist")
        XCTAssertEqual(ran.value, 0)
        let present = try Self.makeExistingFile()
        defer { try? FileManager.default.removeItem(atPath: present) }
        let there = try await DashboardRuntime.render(script: script.replacingOccurrences(of: missing, with: present.replacingOccurrences(of: "\\", with: "\\\\")), data: [:], allowed: ["run:\(present)"], host: host)
        XCTAssertEqual(there.root.children?.first?.text, "null", "a file that exists runs as before")
        XCTAssertEqual(ran.value, 1)
    }

    /// A file that exists on every platform, since `/bin/echo` and `/bin/sh` do not exist on Windows.
    static func makeExistingFile() throws -> String {
        let path = NSTemporaryDirectory() + "ironpet-dashboard-cmd-\(UUID().uuidString)"
        try Data().write(to: URL(fileURLWithPath: path))
        return path
    }

    func testACommandDoesNotRunUntilItIsApproved() async throws {
        let ran = Counter()
        let host = DashboardRuntime.Host(run: { command, args, _ in
            ran.value += 1
            return CommandResult(code: 0, stdout: "\(command) \(args.joined(separator: " "))")
        })
        let script = """
            export default {
              view(ctx) { return Column([Text(String(ctx.data.out ?? "none")), Button({ label: "Go", onClick: () => ironpet.setData({ out: ironpet.run("gh", ["pr", "list", "--json", "number"]).stdout }) })]); }
            };
            """
        let denied = try? await DashboardRuntime.click(script: script, data: [:], allowed: [], host: host, handler: "h0")
        XCTAssertNil(denied, "an unapproved command throws")
        XCTAssertEqual(ran.value, 0)
        do {
            _ = try await DashboardRuntime.click(script: script, data: [:], allowed: [], host: host, handler: "h0")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not an approved command"), "\(error)")
        }
        let allowed = try await DashboardRuntime.click(script: script, data: [:], allowed: ["run:gh pr list"], host: host, handler: "h0")
        XCTAssertEqual(ran.value, 1)
        XCTAssertEqual(allowed.patch["out"] as? String, "gh pr list --json number")
    }

    func testRunMatchesWholeWordsOfTheApprovedPrefix() {
        XCTAssertTrue(DashboardRuntime.runAllowed("gh pr list", by: ["run:gh pr list"]))
        XCTAssertTrue(DashboardRuntime.runAllowed("gh pr list --json x", by: ["run:gh pr list"]))
        XCTAssertFalse(DashboardRuntime.runAllowed("gh pr listing", by: ["run:gh pr list"]))
        XCTAssertFalse(DashboardRuntime.runAllowed("gh pr merge 1", by: ["run:gh pr list"]))
        XCTAssertFalse(DashboardRuntime.runAllowed("gh", by: ["run:gh pr list"]))
        XCTAssertFalse(DashboardRuntime.runAllowed("rm -rf /", by: ["network:api.github.com", "prompt"]))
    }

    func testNetworkOnlyReachesApprovedHosts() async throws {
        let host = DashboardRuntime.Host(fetch: { url, _, _, _, _ in .init(status: 200, body: url.absoluteString) })
        let script = "export default { view() { return Column([Button({ label: 'x', onClick: () => ironpet.setData({ body: ironpet.fetch('https://api.github.com/x').body }) })]); } };"
        let ok = try await DashboardRuntime.click(script: script, data: [:], allowed: ["network:api.github.com"], host: host, handler: "h0")
        XCTAssertEqual(ok.patch["body"] as? String, "https://api.github.com/x")
        do {
            _ = try await DashboardRuntime.click(script: script, data: [:], allowed: ["network:example.com"], host: host, handler: "h0")
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not an approved host"), "\(error)")
        }
    }

    func testReadingIronPetDataNeedsTheCapability() async throws {
        let host = DashboardRuntime.Host(read: { name in name == "inbox" ? [["id": "1", "title": "Reply"]] : [] })
        let script = "export default { view() { return Column([Text(String(ironpet.inbox().length))]); } };"
        do {
            _ = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: host)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not approved"), "\(error)")
        }
        let out = try await DashboardRuntime.render(script: script, data: [:], allowed: ["read:inbox"], host: host)
        XCTAssertEqual(out.root.children?.first?.text, "1")
    }

    func testPromptsAndOpensHappenOnlyOnAClick() async throws {
        let script = """
            export default {
              view() {
                ironpet.open("https://example.com");
                return Column([]);
              }
            };
            """
        do {
            _ = try await DashboardRuntime.render(script: script, data: [:], allowed: ["prompt"], host: DashboardRuntime.Host())
            XCTFail("a view must not open links")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("only when the user clicks"), "\(error)")
        }
        let clickScript = """
            export default { view() { return Column([
              Button({ label: "Ask", onClick: () => ironpet.prompt("What is in my inbox?") }),
              Button({ label: "Docs", onClick: { open: "https://example.com/docs" } }),
              Button({ label: "Bad", onClick: { open: "javascript:alert(1)" } }),
            ]); } };
            """
        let ask = try await DashboardRuntime.click(script: clickScript, data: [:], allowed: ["prompt"], host: DashboardRuntime.Host(), handler: "h0")
        XCTAssertEqual(ask.effects, [.init(kind: "prompt", value: "What is in my inbox?")])
        let noPrompt = try? await DashboardRuntime.click(script: clickScript, data: [:], allowed: [], host: DashboardRuntime.Host(), handler: "h0")
        XCTAssertNil(noPrompt, "a prompt needs the capability")
        let docs = try await DashboardRuntime.click(script: clickScript, data: [:], allowed: [], host: DashboardRuntime.Host(), handler: "h1")
        XCTAssertEqual(docs.effects, [.init(kind: "open", value: "https://example.com/docs")])
        let bad = try? await DashboardRuntime.click(script: clickScript, data: [:], allowed: [], host: DashboardRuntime.Host(), handler: "h2")
        XCTAssertNil(bad, "only http and https links open")
    }

    func testAViewCannotChangeTheInboxWhileAClickReRendersIt() async throws {
        let script = """
            export default { view() {
              ironpet.inboxDone("a");
              return Column([Button({ label: "Go", onClick: () => ironpet.setData({ clicked: true }) })]);
            } };
            """
        nonisolated(unsafe) var writes: [String] = []
        let host = DashboardRuntime.Host(write: { op, id in writes.append("\(op):\(id)"); return nil })
        let outcome = try? await DashboardRuntime.click(script: script, data: [:], allowed: ["write:inbox"], host: host, handler: "h0")
        XCTAssertNil(outcome, "the view's call is refused, so the click fails")
        XCTAssertEqual(writes, [], "nothing reached the inbox")
    }

    // MARK: Store, approval and storage

    func testStoreWritesFilesAndReloadsAnEdit() throws {
        let store = makeStore()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work"), script: countScript)
        store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("work/manifest.json").path))
        XCTAssertEqual(store.dashboards.map(\.id), ["work"])
        // An edit on disk, as an agent or an editor would make it, is picked up.
        try Data("export default () => Column([]);".utf8).write(to: root.appendingPathComponent("work/main.js"))
        let later = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: root.appendingPathComponent("work/main.js").path)
        store.reload()
        XCTAssertEqual(store.dashboard("work")?.script, "export default () => Column([]);")
    }

    func testABadManifestIsLeftOutAndReported() throws {
        let store = makeStore()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("broken"), withIntermediateDirectories: true)
        try Data(#"{"title": "x", "icon": "not a symbol!"}"#.utf8).write(to: root.appendingPathComponent("broken/manifest.json"))
        store.reload(force: true)
        XCTAssertTrue(store.dashboards.isEmpty)
        XCTAssertNotNil(store.problems["broken"])
    }

    // S4: an approved dashboard that gains a capability asks again, and only for the new one.
    func testAnEditThatAddsACapabilityAsksAgain() throws {
        let store = makeStore()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: .init(run: ["gh pr list"], prompt: true)), script: countScript)
        XCTAssertEqual(store.undecided("work"), ["run:gh pr list", "prompt"])
        XCTAssertEqual(store.allowed("work"), [], "nothing runs before the user approves")
        try store.approve("work")
        XCTAssertEqual(store.undecided("work"), [])
        XCTAssertEqual(store.allowed("work"), ["run:gh pr list", "prompt"])
        try store.update("work", manifest: DashboardManifest(title: "Work", capabilities: .init(run: ["gh pr list", "gh pr view"], write: ["inbox"], prompt: true)))
        XCTAssertEqual(store.undecided("work"), ["run:gh pr view", "write:inbox"])
        XCTAssertEqual(store.allowed("work"), ["run:gh pr list", "prompt"], "the new capabilities do not run until approved")
        try store.deny("work")
        XCTAssertEqual(store.undecided("work"), [])
        XCTAssertEqual(store.allowed("work"), ["run:gh pr list", "prompt"], "a denial keeps what was approved before")
    }

    // Item 9: "Ask again" puts an approved or denied dashboard back to waiting, as a new one is.
    func testAskAgainPutsAnApprovedDashboardBackToPendingAndSurvivesARestart() throws {
        let store = makeStore()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: .init(run: ["gh pr list"], prompt: true)), script: countScript)
        try store.approve("work")
        XCTAssertEqual(store.undecided("work"), [])
        XCTAssertTrue(store.wasDecided("work"))
        try store.resetApproval("work")
        XCTAssertEqual(store.undecided("work"), ["run:gh pr list", "prompt"])
        XCTAssertFalse(store.wasDecided("work"), "it reads \"Add\" again, as a new dashboard does")
        XCTAssertEqual(store.allowed("work"), [], "nothing runs before the next decision")
        BackgroundIO.waitForAll()
        XCTAssertEqual(makeStore().undecided("work"), ["run:gh pr list", "prompt"])
        XCTAssertThrowsError(try store.resetApproval("missing"))
    }

    func testADenialIsReportedAndAskAgainClearsIt() throws {
        let store = makeStore()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: .init(prompt: true)), script: countScript)
        XCTAssertFalse(store.hasDenied("work"))
        try store.deny("work")
        XCTAssertTrue(store.hasDenied("work"))
        try store.resetApproval("work")
        XCTAssertFalse(store.hasDenied("work"))
        XCTAssertEqual(store.undecided("work"), ["prompt"])
    }

    func testApprovalsSurviveARestartAndAreNotInTheDashboardFolder() throws {
        let store = makeStore()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: .init(prompt: true)), script: countScript)
        try store.approve("work")
        BackgroundIO.waitForAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("work/approvals.json").path))
        let again = makeStore()
        XCTAssertEqual(again.allowed("work"), ["prompt"])
    }

    func testAFolderRemovedByHandTakesItsApprovalsWithIt() throws {
        let store = makeStore()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: .init(prompt: true)), script: countScript)
        try store.approve("work")
        store.flush()
        try FileManager.default.removeItem(at: root.appendingPathComponent("work"))
        store.reload()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: .init(prompt: true)), script: countScript)
        XCTAssertEqual(store.undecided("work"), ["prompt"], "a new dashboard with a reused id starts unapproved")
    }

    func testStorageMergesAndRemovesKeys() throws {
        let store = makeStore()
        try store.create(id: "work", manifest: DashboardManifest(title: "Work"), script: countScript)
        try store.merge("work", ["count": 3, "name": "a"])
        try store.merge("work", ["name": NSNull(), "extra": ["x": 1]])
        let data = store.data("work")
        XCTAssertEqual(data["count"] as? Int, 3)
        XCTAssertNil(data["name"])
        XCTAssertNotNil(data["extra"])
        XCTAssertThrowsError(try store.setData("work", ["big": String(repeating: "x", count: DashboardStore.maxStorageBytes)]))
        XCTAssertThrowsError(try store.merge("missing", ["a": 1]))
    }

    // MARK: API

    // S2
    func testTheSidebarCountFollowsTheManifestAndTheData() throws {
        XCTAssertEqual(DashboardCount.value(showsCount: true, reported: nil, data: ["count": 3]), 3)
        XCTAssertNil(DashboardCount.value(showsCount: false, reported: nil, data: ["count": 3]), "count turned off shows no number")
        XCTAssertEqual(DashboardCount.value(showsCount: true, reported: 7, data: ["count": 3]), 7, "what the script reports wins")
        XCTAssertNil(DashboardCount.value(showsCount: true, reported: nil, data: [:]))
        XCTAssertEqual(DashboardCount.value(showsCount: true, reported: nil, data: ["count": -2]), 0)
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Inbox count", count: true, script: countScript))
        XCTAssertEqual(made.id, "inbox-count")
        XCTAssertNil(made.count)
        try api.post(id: "inbox-count", patch: ["count": 3])
        XCTAssertEqual(api.list().first?.count, 3)
        try api.update(UpdateDashboardRequest(id: "inbox-count", count: false))
        XCTAssertNil(api.list().first?.count)
        XCTAssertEqual(api.list().first?.showsCount, false)
    }

    func testCreatingTwiceFromTheSameTitleGivesDistinctIds() throws {
        let api = makeAPI()
        let a = try api.create(CreateDashboardRequest(title: "Board", script: countScript))
        let b = try api.create(CreateDashboardRequest(title: "Board", script: countScript))
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertThrowsError(try api.create(CreateDashboardRequest(id: a.id, title: "Board", script: countScript)))
        XCTAssertThrowsError(try api.create(CreateDashboardRequest(title: "x", icon: "bad icon", script: countScript)))
        XCTAssertThrowsError(try api.create(CreateDashboardRequest(title: "x", script: "no export")))
    }

    // S5
    func testAButtonThatPromptsSendsTheTextToTheChat() async throws {
        let sent = Sent()
        let api = makeAPI(sources: .init(prompt: { text, dashboard in sent.items.append((text, dashboard)) }))
        let script = "export default { view() { return Column([Button({ label: 'Ask', onClick: { prompt: 'Look at ironpet#376' } })]); } };"
        try api.create(CreateDashboardRequest(title: "Work", capabilities: .init(prompt: true), script: script))
        let view = try await api.view("work")
        let action = try XCTUnwrap(view.root?.children?.first?.action)
        var result = try await api.click(DashboardClickRequest(id: "work", handler: action))
        XCTAssertNotNil(result.error, "not approved yet")
        XCTAssertTrue(sent.items.isEmpty)
        try api.approve("work")
        result = try await api.click(DashboardClickRequest(id: "work", handler: action))
        XCTAssertNil(result.error)
        XCTAssertEqual(sent.items.first?.0, "Look at ironpet#376")
        XCTAssertEqual(sent.items.first?.1, "work")
        XCTAssertEqual(result.effects, [.init(kind: "chat")])
    }

    func testAClickThatChangesDataUpdatesStorage() async throws {
        let api = makeAPI()
        let script = "export default { view(ctx) { return Column([Text(String(ctx.data.n ?? 0)), Button({ label: '+', onClick: () => ironpet.setData({ n: (ironpet.data.n ?? 0) + 1 }) })]); } };"
        try api.create(CreateDashboardRequest(title: "Counter", script: script))
        let view = try await api.view("counter")
        _ = try await api.click(DashboardClickRequest(id: "counter", handler: try XCTUnwrap(view.root?.children?.last?.action)))
        _ = try await api.click(DashboardClickRequest(id: "counter", handler: try XCTUnwrap(view.root?.children?.last?.action)))
        XCTAssertEqual(api.store.data("counter")["n"] as? Int, 2)
        let after = try await api.view("counter")
        XCTAssertEqual(after.root?.children?.first?.text, "2")
    }

    func testAFailingScriptShowsItsReasonInsteadOfThrowing() async throws {
        let api = makeAPI()
        try api.create(CreateDashboardRequest(title: "Broken", script: "export default { view() { throw new Error('boom'); } };"))
        let view = try await api.view("broken")
        XCTAssertNil(view.root)
        XCTAssertTrue(view.error?.contains("boom") == true, "\(String(describing: view.error))")
    }

    // S6
    func testAPostToStorageIsPublishedSoAnOpenDashboardRefreshes() throws {
        let bus = APIEventBus()
        let store = makeStore()
        store.events = bus
        let api = makeAPI(store)
        try api.create(CreateDashboardRequest(title: "Board", script: countScript))
        var seen: [APIEvent] = []
        let subscription = bus.subscribe { seen.append($0) }
        var changes = 0
        let token = api.changes.observe { changes += 1 }
        try api.post(id: "board", patch: ["count": 9])
        XCTAssertEqual(seen.filter { $0.kind == .dashboardsChanged && $0.id == "board" }.count, 1)
        XCTAssertGreaterThan(changes, 0)
        subscription.cancel()
        withExtendedLifetime(token) {}
    }

    // S9
    func testDeletingRemovesTheIconTheStorageAndRefusesLaterPosts() throws {
        let api = makeAPI()
        try api.create(CreateDashboardRequest(title: "Board", capabilities: .init(prompt: true), script: countScript))
        try api.approve("board")
        try api.post(id: "board", patch: ["count": 2])
        let folder = api.store.paths.folder("board")
        api.store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("storage.json").path))
        try api.delete("board")
        api.store.flush()
        XCTAssertTrue(api.list().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertThrowsError(try api.post(id: "board", patch: ["count": 3])) { error in
            XCTAssertEqual((error as? APIError)?.code, .notFound)
        }
        XCTAssertThrowsError(try api.post(DashboardPostRequest(id: "board", data: "{\"count\":3}")))
        api.store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "a refused post must not recreate the folder")
        // A new dashboard with the same id does not inherit the old approval.
        try api.create(CreateDashboardRequest(id: "board", title: "Board", capabilities: .init(prompt: true), script: countScript))
        XCTAssertEqual(api.store.allowed("board"), [])
    }

    func testChangingTheIconNeverAsksForApproval() throws {
        let api = makeAPI()
        try api.create(CreateDashboardRequest(title: "Board", icon: "chart.bar", script: countScript))
        try api.setAppearance(id: "board", icon: "tray", color: "orange")
        XCTAssertEqual(api.list().first?.icon, "tray")
        XCTAssertEqual(api.list().first?.color, "orange")
        XCTAssertThrowsError(try api.setAppearance(id: "board", icon: "bad icon", color: nil))
        XCTAssertThrowsError(try api.setAppearance(id: "board", icon: nil, color: "mauve"))
    }

    // S3 and S6
    func testRenamingKeepsTheIdDataApprovalsAndSurvivesARestart() throws {
        let api = makeAPI()
        try api.create(CreateDashboardRequest(id: "work", title: "Work", icon: "chart.bar", capabilities: .init(prompt: true), script: countScript))
        try api.approve("work")
        try api.post(id: "work", patch: ["count": 3])
        try api.setAppearance(id: "work", title: "  Projects \n", icon: "hammer", color: "teal")
        let detail = try api.get("work")
        for summary in [try XCTUnwrap(api.list().first), detail.dashboard] {
            XCTAssertEqual(summary.id, "work")
            XCTAssertEqual(summary.title, "Projects")
            XCTAssertEqual(summary.icon, "hammer")
            XCTAssertEqual(summary.color, "teal")
        }
        XCTAssertEqual(detail.manifest.title, "Projects")
        XCTAssertEqual(api.store.undecided("work"), [])
        XCTAssertEqual(api.store.data("work")["count"] as? Int, 3)
        XCTAssertNoThrow(try api.post(id: "work", patch: ["count": 4]))
        XCTAssertEqual(api.store.data("work")["count"] as? Int, 4)
        api.store.flush()

        let again = makeAPI()
        XCTAssertEqual(again.list().map(\.title), ["Projects"])
        XCTAssertEqual(again.list().first?.icon, "hammer")
        XCTAssertEqual(again.list().first?.color, "teal")
        XCTAssertEqual(again.store.undecided("work"), [])
    }

    func testARenameRefusesAnEmptyOrLongName() throws {
        let api = makeAPI()
        try api.create(CreateDashboardRequest(id: "work", title: "Work", script: countScript))
        for bad in ["", "   ", "\n", String(repeating: "a", count: 61)] {
            XCTAssertThrowsError(try api.setAppearance(id: "work", title: bad)) { XCTAssertEqual(($0 as? APIError)?.code, .invalid) }
        }
        XCTAssertEqual(api.list().first?.title, "Work")
        XCTAssertNoThrow(try api.setAppearance(id: "work", title: String(repeating: "a", count: 60)))
    }

    // S8
    func testTheRPCMethodRenamesWithATitleAndRefusesABadOne() async throws {
        let rig = try ContractRig()
        _ = try rig.api.dashboards.create(CreateDashboardRequest(id: "work", title: "Work", icon: "briefcase", script: countScript))
        func call(_ params: String) async throws -> JSONRPCResponse {
            let line = #"{"jsonrpc":"2.0","id":1,"method":"dashboards.setAppearance","params":\#(params)}"#
            return try JSONDecoder().decode(JSONRPCResponse.self, from: await rig.dispatcher.handle(line: Data(line.utf8)))
        }
        let ok = try await call(#"{"id":"work","title":" Projects ","icon":"hammer"}"#)
        XCTAssertNil(ok.error)
        XCTAssertEqual(rig.api.dashboards.list().first?.title, "Projects")
        XCTAssertEqual(rig.api.dashboards.list().first?.icon, "hammer")
        let bad = try await call(#"{"id":"work","title":"   "}"#)
        XCTAssertNotNil(bad.error)
        XCTAssertEqual(rig.api.dashboards.list().first?.title, "Projects")
    }

    // S7
    func testAnAgentUpdatingOnlyTheScriptKeepsTheRenamedTitle() throws {
        let api = makeAPI()
        try api.create(CreateDashboardRequest(id: "work", title: "Work", script: countScript))
        try api.setAppearance(id: "work", title: "Projects")
        try api.update(UpdateDashboardRequest(id: "work", script: countScript + "\n// v2"))
        XCTAssertEqual(api.list().first?.title, "Projects")
    }

    // MARK: The pet's tools

    // S1 and S7
    func testThePetCreatesADashboardAndReadsItsData() async throws {
        let api = makeAPI()
        let created = DashboardMCP.call("dashboards_create", [
            "title": "Inbox count", "icon": "tray", "count": true, "script": countScript,
        ], api: api)
        guard case .success(let value) = created, let object = value as? [String: Any] else { return XCTFail("\(created)") }
        XCTAssertEqual(object["id"] as? String, "inbox-count")
        XCTAssertNil(object["note"], "no capabilities, nothing to approve")
        XCTAssertEqual(api.list().map(\.title), ["Inbox count"])
        _ = DashboardMCP.call("dashboards_post", ["id": "inbox-count", "data": ["count": 3, "items": ["a", "b", "c"]]], api: api)
        guard case .success(let one) = DashboardMCP.call("dashboards_data", ["id": "inbox-count"], api: api),
              let single = one as? [String: Any], let data = single["data"] as? [String: Any] else { return XCTFail() }
        XCTAssertEqual(data["count"] as? Int, 3)
        guard case .success(let all) = DashboardMCP.call("dashboards_data", [:], api: api), let list = all as? [[String: Any]] else { return XCTFail() }
        XCTAssertEqual(list.map { $0["id"] as? String }, ["inbox-count"])
        XCTAssertEqual((list.first?["data"] as? [String: Any])?["items"] as? [String], ["a", "b", "c"])
        let view = try await api.view("inbox-count")
        XCTAssertEqual(view.root?.children?.first?.value, "3", "opening the dashboard shows the count the data holds")
    }

    func testThePetIsToldWhenACapabilityWaitsForTheUser() throws {
        let api = makeAPI()
        guard case .success(let value) = DashboardMCP.call("dashboards_create", [
            "title": "Work", "script": countScript, "capabilities": ["run": ["gh pr list"]],
        ], api: api), let object = value as? [String: Any] else { return XCTFail() }
        XCTAssertEqual(object["approval"] as? String, "pending")
        XCTAssertNotNil(object["note"])
        XCTAssertEqual(api.list().first?.capabilities.map(\.kind), ["run"])
        XCTAssertEqual(api.list().first?.capabilities.first?.isNew, false, "a new dashboard has no New tags")
        try api.approve("work")
        guard case .success = DashboardMCP.call("dashboards_update", ["id": "work", "capabilities": ["run": ["gh pr list"], "prompt": true]], api: api) else { return XCTFail() }
        XCTAssertEqual(api.list().first?.approval, "pending")
        XCTAssertEqual(api.list().first?.capabilities.map { "\($0.kind):\($0.isNew)" }, ["run:false", "prompt:true"])
    }

    func testToolsRejectBadInput() {
        let api = makeAPI()
        for args: [String: Any] in [["title": "x"], ["script": "x"], ["title": "x", "script": countScript, "capabilities": ["read": ["passwords"]]],
                                    ["title": "x", "script": countScript, "capabilities": ["network": ["not a host"]]]] {
            guard case .failure = DashboardMCP.call("dashboards_create", args, api: api) else { return XCTFail("\(args)") }
        }
        XCTAssertTrue(api.list().isEmpty)
        XCTAssertTrue(MCPEndpoint.tools.contains { $0["name"] as? String == "dashboards_create" })
        XCTAssertEqual(DashboardMCP.names, Set(DashboardMCP.tools.compactMap { $0["name"] as? String }))
    }

    // MARK: Phone routes

    func testThePhoneListsViewsAndChangesTheIcon() async throws {
        let rig = try ContractRig()
        let remote = RemoteDashboards(api: rig.api)
        _ = try rig.api.dashboards.create(CreateDashboardRequest(id: "work", title: "Work", icon: "briefcase", count: true, script: countScript))
        let listed = remote.list()["dashboards"] as? [[String: Any]]
        XCTAssertEqual(listed?.first?["id"] as? String, "work")
        XCTAssertEqual(listed?.first?["icon"] as? String, "briefcase")
        let view = try await remote.view("work")
        XCTAssertNotNil(view["root"])
        let changed = try remote.setAppearance("work", ["icon": "hammer", "color": "teal"])
        XCTAssertEqual(changed["icon"] as? String, "hammer")
        XCTAssertEqual(changed["color"] as? String, "teal")
        let renamed = try remote.setAppearance("work", ["title": "Projects"])
        XCTAssertEqual(renamed["title"] as? String, "Projects")
        XCTAssertEqual(renamed["icon"] as? String, "hammer", "a title alone leaves the icon")
        let all = try remote.setAppearance("work", ["title": "Plans", "icon": "star", "color": "red"])
        XCTAssertEqual([all["title"], all["icon"], all["color"]] as? [String], ["Plans", "star", "red"])
        for bad: [String: Any] in [[:], ["title": ""], ["title": "   "], ["title": String(repeating: "a", count: 61)], ["title": 5]] {
            XCTAssertThrowsError(try remote.setAppearance("work", bad), "\(bad)")
        }
        XCTAssertEqual(rig.api.dashboards.list().first?.title, "Plans")
        XCTAssertThrowsError(try remote.setAppearance("missing", ["icon": "star"]))
        do { _ = try await remote.click("work", [:]); XCTFail("a click needs a handler") } catch {}
    }

    // MARK: Phone approval

    private let focusScript = "export default { view() { return Column([Button({ label: 'Focus', onClick: () => ironpet.run('herdr-app', ['do', 'agent.focus']) })]); } };"

    private func pendingRig(_ ran: Counter = Counter()) throws -> (rig: ContractRig, remote: RemoteDashboards) {
        let rig = try ContractRig()
        rig.api.dashboards.host = DashboardRuntime.Host(run: { _, _, _ in ran.value += 1; return CommandResult(code: 0, stdout: "") })
        _ = try rig.api.dashboards.create(CreateDashboardRequest(id: "focus", title: "Focus", capabilities: .init(run: ["herdr-app do agent.focus"]), script: focusScript))
        return (rig, RemoteDashboards(api: rig.api))
    }

    private func click(_ api: DashboardsAPI) async throws -> RemoteDashboardClick {
        let view = try await api.view("focus")
        let action = try XCTUnwrap(view.root?.children?.first?.action)
        return try await api.click(DashboardClickRequest(id: "focus", handler: action))
    }

    // S1 (Mac side): the list carries the pending tokens the phone shows and sends back.
    func testThePhoneListShowsThePendingRequest() async throws {
        let (_, remote) = try pendingRig()
        let item = try XCTUnwrap((remote.list()["dashboards"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["approval"] as? String, "pending")
        XCTAssertEqual(item["pending_tokens"] as? [String], ["run:herdr-app do agent.focus"])
        XCTAssertEqual(item["decided"] as? Bool, false)
        let row = try XCTUnwrap((item["capabilities"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["title"] as? String, "Run commands")
        XCTAssertTrue((row["detail"] as? String ?? "").contains("herdr-app do agent.focus"))
    }

    // S2: the phone's approve reaches the store for the shown set and the dashboard's call then runs.
    func testApprovingOnThePhoneLetsTheDashboardRun() async throws {
        let ran = Counter()
        let (rig, remote) = try pendingRig(ran)
        let before = try await click(rig.api.dashboards)
        XCTAssertNotNil(before.error, "refused before the decision")
        XCTAssertEqual(ran.value, 0)
        let answer = try remote.approve("focus", ["tokens": ["run:herdr-app do agent.focus"]])
        XCTAssertEqual(answer["approval"] as? String, "approved")
        XCTAssertEqual(rig.api.dashboards.store.allowed("focus"), ["run:herdr-app do agent.focus"])
        let after = try await click(rig.api.dashboards)
        XCTAssertNil(after.error)
        XCTAssertEqual(ran.value, 1)
    }

    // S3: Deny is recorded, the Mac is not pending any more, and the call keeps failing as not approved.
    func testDenyingOnThePhoneKeepsTheCommandOffAndEndsTheRequest() async throws {
        let ran = Counter()
        let (rig, remote) = try pendingRig(ran)
        let answer = try remote.deny("focus", ["tokens": ["run:herdr-app do agent.focus"]])
        XCTAssertEqual(answer["approval"] as? String, "approved", "nothing is pending, so no one is asked again")
        XCTAssertEqual(rig.api.dashboards.store.undecided("focus"), [])
        XCTAssertEqual(rig.api.dashboards.store.allowed("focus"), [])
        let result = try await click(rig.api.dashboards)
        XCTAssertTrue(try XCTUnwrap(result.error).contains("not an approved command"))
        XCTAssertEqual(ran.value, 0)
    }

    // S5: a decision on a list that is not the pending one changes nothing, and an edit that widens the set asks again for the new token only.
    func testAPhoneDecisionOnAStaleOrWiderListIsRefused() async throws {
        let (rig, remote) = try pendingRig()
        let api = rig.api.dashboards
        XCTAssertThrowsError(try remote.approve("focus", [:]), "a decision without the list it showed is refused")
        XCTAssertThrowsError(try remote.approve("focus", ["tokens": ["run:herdr-app do agent.focus", "run:rm -rf"]]))
        XCTAssertThrowsError(try remote.approve("focus", ["tokens": [String]()]))
        XCTAssertThrowsError(try remote.deny("focus", ["tokens": ["run:something else"]]))
        XCTAssertEqual(api.store.allowed("focus"), [])
        XCTAssertEqual(api.store.undecided("focus"), ["run:herdr-app do agent.focus"])
        _ = try remote.approve("focus", ["tokens": ["run:herdr-app do agent.focus"]])
        try api.update(UpdateDashboardRequest(id: "focus", capabilities: .init(run: ["herdr-app do agent.focus", "herdr-app do agent.close"])))
        let item = try XCTUnwrap((remote.list()["dashboards"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["pending_tokens"] as? [String], ["run:herdr-app do agent.close"])
        XCTAssertEqual(item["decided"] as? Bool, true)
        // The phone still holds the old list, which is no longer the pending one.
        XCTAssertThrowsError(try remote.approve("focus", ["tokens": ["run:herdr-app do agent.focus"]]))
        XCTAssertThrowsError(try remote.approve("focus", ["tokens": ["run:herdr-app do agent.close", "run:herdr-app do agent.focus"]]))
        XCTAssertEqual(api.store.allowed("focus"), ["run:herdr-app do agent.focus"])
        _ = try remote.approve("focus", ["tokens": ["run:herdr-app do agent.close"]])
        XCTAssertEqual(api.store.allowed("focus"), ["run:herdr-app do agent.focus", "run:herdr-app do agent.close"])
    }

    // A capability the user denied earlier is not approved by a later Approve on a new one.
    func testApprovingAWidenedRequestKeepsAnEarlierDenialOff() async throws {
        let (rig, remote) = try pendingRig()
        let api = rig.api.dashboards
        _ = try remote.deny("focus", ["tokens": ["run:herdr-app do agent.focus"]])
        try api.update(UpdateDashboardRequest(id: "focus", capabilities: .init(run: ["herdr-app do agent.focus", "herdr-app do agent.close"])))
        _ = try remote.approve("focus", ["tokens": ["run:herdr-app do agent.close"]])
        XCTAssertEqual(api.store.allowed("focus"), ["run:herdr-app do agent.close"])
    }

    // S4 (store side): the Mac's sheet closes when the pending list empties, which a phone decision does through the same change signal.
    func testAPhoneDecisionFiresTheChangeTheMacSheetWatches() async throws {
        let (rig, remote) = try pendingRig()
        var fired = 0
        let token = rig.api.dashboards.changes.observe { fired += 1 }
        _ = try remote.approve("focus", ["tokens": ["run:herdr-app do agent.focus"]])
        XCTAssertGreaterThan(fired, 0)
        withExtendedLifetime(token) {}
        XCTAssertEqual(rig.api.dashboards.list().first?.approval, "approved")
    }

    func testADeletedDashboardRefusesAutomationPosts() async throws {
        let rig = try ContractRig()
        _ = try rig.api.dashboards.create(CreateDashboardRequest(id: "feed", title: "Feed", script: countScript))
        try rig.api.dashboards.post(id: "feed", patch: ["count": 4])
        XCTAssertTrue(try rig.api.dashboards.data("feed").data.contains("4"))
        try rig.api.dashboards.delete("feed")
        XCTAssertThrowsError(try rig.api.dashboards.post(id: "feed", patch: ["count": 5]))
        XCTAssertTrue(rig.api.dashboards.list().isEmpty)
    }

    // MARK: Click error banner

    func testClickErrorSplitsTheMessageFromTheStack() {
        let error = DashboardClickError(message: "Error: boom\n    at run (prelude.js:17:33)\n    at click (prelude.js:30:5)")
        XCTAssertEqual(error.summary, "boom")
        XCTAssertEqual(error.stack, "at run (prelude.js:17:33)\nat click (prelude.js:30:5)")
        XCTAssertNil(error.need)
        XCTAssertNil(DashboardClickError(message: "plain failure").stack)
    }

    func testClickErrorNamesTheRefusedCommandAndHost() {
        let run = DashboardClickError(message: "Error: the dashboard may not run \"/usr/bin/open fabrik://item_m2jbvha2\": it is not an approved command\n    at __host (prelude.js:4:29)")
        XCTAssertEqual(run.need, .init(kind: .run, value: "/usr/bin/open fabrik://item_m2jbvha2"))
        XCTAssertEqual(run.need?.token, "run:/usr/bin/open fabrik://item_m2jbvha2")
        XCTAssertEqual(run.stack, "at __host (prelude.js:4:29)")
        let host = DashboardClickError(message: "the dashboard may not reach API.Example.com: it is not an approved host")
        XCTAssertEqual(host.need, .init(kind: .network, value: "api.example.com"))
        XCTAssertNil(DashboardClickError(message: "the dashboard may not reach bad host!: it is not an approved host").need)
        XCTAssertNil(DashboardClickError(message: "the dashboard may not read inbox: it is not approved").need)
    }

    // S2: Approve adds only the refused command, and the same click then runs.
    func testAllowingARefusedCommandApprovesOnlyThatCommand() async throws {
        let ran = Counter()
        let command = try Self.makeExistingFile()
        defer { try? FileManager.default.removeItem(atPath: command) }
        let api = makeAPI(host: DashboardRuntime.Host(run: { _, _, _ in ran.value += 1; return CommandResult(code: 0, stdout: "") }))
        let script = "export default { view() { return Column([Button({ label: 'Go', onClick: () => ironpet.run(\(String(reflecting: command)), ['fabrik://x']) })]); } };"
        try api.create(CreateDashboardRequest(title: "Work", capabilities: .init(prompt: true), script: script))
        let view = try await api.view("work")
        let action = try XCTUnwrap(view.root?.children?.first?.action)
        let refused = try await api.click(DashboardClickRequest(id: "work", handler: action))
        let error = DashboardClickError(message: try XCTUnwrap(refused.error))
        let need = try XCTUnwrap(error.need)
        XCTAssertEqual(need.value, "\(command) fabrik://x")
        XCTAssertEqual(ran.value, 0)
        try api.allow("work", need)
        XCTAssertEqual(api.list().first?.capabilities.first { $0.kind == "run" }?.isNew, false)
        let again = try await api.click(DashboardClickRequest(id: "work", handler: action))
        XCTAssertNil(again.error)
        XCTAssertEqual(ran.value, 1)
        let store = makeStore()
        XCTAssertEqual(store.allowed("work"), ["run:\(command) fabrik://x"])
        XCTAssertEqual(store.undecided("work"), ["prompt"], "the prompt capability the dashboard declared is still undecided")
    }

    func testAllowingARefusedHostDeclaresItOnce() async throws {
        let store = makeStore()
        try store.create(id: "feed", manifest: DashboardManifest(title: "Feed"), script: countScript)
        let need = DashboardClickError.Need(kind: .network, value: "api.example.com")
        try store.allow("feed", need)
        try store.allow("feed", need)
        XCTAssertEqual(store.dashboard("feed")?.manifest.capabilities.network, ["api.example.com"])
        XCTAssertEqual(store.allowed("feed"), ["network:api.example.com"])
    }

    // S4: a script that catches its own error gives no error to show.
    func testAScriptThatCatchesItsOwnErrorReportsNone() async throws {
        let api = makeAPI()
        let script = "export default { view() { return Column([Button({ label: 'Go', onClick: () => { try { ironpet.run('rm', []); } catch (e) { ironpet.setData({ caught: true }); } } })]); } };"
        try api.create(CreateDashboardRequest(title: "Safe", script: script))
        let view = try await api.view("safe")
        let action = try XCTUnwrap(view.root?.children?.first?.action)
        let result = try await api.click(DashboardClickRequest(id: "safe", handler: action))
        XCTAssertNil(result.error)
    }
}

private final class Counter { var value = 0 }
private final class Sent { var items: [(String, String)] = [] }
