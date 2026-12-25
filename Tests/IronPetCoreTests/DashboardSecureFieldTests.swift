import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `SecureField`: the typed text reaches the stdin of an approved command and never the script.
@MainActor
final class DashboardSecureFieldTests: XCTestCase {
    private var root: URL!
    private let password = "  p ä$\"x\\' 🙂 tab\t "

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-secure-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// What the host's command functions were asked.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _stdin: [Data] = []
        private var _plain: [[String]] = []
        var stdin: [Data] { lock.lock(); defer { lock.unlock() }; return _stdin }
        var plain: [[String]] { lock.lock(); defer { lock.unlock() }; return _plain }
        func input(_ data: Data) { lock.lock(); _stdin.append(data); lock.unlock() }
        func run(_ line: [String]) { lock.lock(); _plain.append(line); lock.unlock() }
    }

    private func host(_ calls: Calls) -> DashboardRuntime.Host {
        DashboardRuntime.Host(run: { command, args, _ in
            calls.run([command] + args)
            return CommandResult(code: 0, stdout: "plain")
        }, runWithInput: { _, _, _, data in
            calls.input(data)
            return CommandResult(code: 0, stdout: "ok")
        })
    }

    private func makeAPI(_ calls: Calls) -> DashboardsAPI {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.host = host(calls)
        api.stepDeadline = 2
        return api
    }

    private func nodes(_ node: DashboardNode) -> [DashboardNode] { [node] + (node.children ?? []).flatMap(nodes) }

    private let objectScript = """
        export default {
          view(ctx) {
            return Column([
              Text(ctx.data.done ? "done" : "asking"),
              Sheet({ title: "Unlock", open: true, onClose: () => {}, children: [
                Text("Type it."),
                SecureField({ placeholder: "Password", button: "Unlock", onSubmit: (pw) => {
                  const r = ironpet.run("cat", [], { stdin: pw });
                  ironpet.setData({ done: r.code === 0, out: r.stdout });
                } }),
                TextField({ onSubmit: (v) => ironpet.setData({ typed: v }) }),
                Button({ label: "Plain", onClick: () => ironpet.setData({ clicked: true }) }),
              ] }),
            ]);
          }
        };
        """

    private let classScript = """
        export default class extends Dashboard {
          init(ctx, cx) { this.done = false; }
          render(ctx) {
            return Column([
              Text(this.done ? "done" : "asking"),
              Sheet({ title: "Unlock", open: true, onClose: (cx) => {}, children: [
                SecureField({ placeholder: "Password", button: "Unlock", onSubmit: (pw, cx) => {
                  const r = ironpet.run("cat", [], { stdin: pw });
                  this.done = r.code === 0;
                  cx.notify();
                } }),
                TextField({ onSubmit: (v, cx) => { this.typed = v; cx.notify(); } }),
                Button({ label: "Plain", onClick: (cx) => { this.clicked = true; cx.notify(); } }),
              ] }),
            ]);
          }
        }
        """

    private func open(_ api: DashboardsAPI, script: String) async throws -> (id: String, view: RemoteDashboardView) {
        let made = try api.create(CreateDashboardRequest(title: "Vault", capabilities: DashboardCapabilities(run: ["cat"]), script: script))
        try? api.store.approve(made.id)
        let view = try await api.view(made.id)
        return (made.id, view)
    }

    private func field(_ view: RemoteDashboardView, _ type: String) throws -> DashboardNode {
        try XCTUnwrap(nodes(try XCTUnwrap(view.root, view.error ?? "no view")).first { $0.type == type }, "no \(type)")
    }

    // MARK: S1

    func testTheTextReachesStdinExactlyForAnObjectAndAClassDashboard() async throws {
        for script in [objectScript, classScript] {
            let calls = Calls()
            let api = makeAPI(calls)
            let (id, view) = try await open(api, script: script)
            let secure = try field(view, "securefield")
            XCTAssertNil(secure.value)
            XCTAssertNil(secure.action)
            XCTAssertEqual(secure.label, "Unlock")
            XCTAssertEqual(secure.placeholder, "Password")
            let result = try await api.click(DashboardClickRequest(id: id, handler: try XCTUnwrap(secure.submit), secret: password))
            XCTAssertNil(result.error)
            XCTAssertEqual(calls.stdin, [Data(password.utf8)])
            XCTAssertTrue(calls.plain.isEmpty)
            XCTAssertEqual(api.secrets.count, 0, "the handle is gone after the click")
            api.close(id)
        }
    }

    func testCatReturnsTheTextThroughTheRealHost() async throws {
        #if os(Windows)
        throw XCTSkip("the real host runs /usr/bin/env cat, which Windows does not have")
        #endif
        let spawner = POSIXProcessSpawner()
        let host = DashboardRuntime.Host.system(spawner: spawner, read: { _ in [] }, write: { _, _ in nil })
        let secrets = DashboardSecrets()
        var scoped = host
        scoped.takeSecret = { secrets.take($0, scope: "d|mac") }
        let script = """
            export default { view() { return Column([SecureField({ onSubmit: (pw) => { const r = ironpet.run("cat", [], { stdin: pw }); ironpet.setData({ out: r.stdout, code: r.code }); } })]); } };
            """
        let rendered = try await DashboardRuntime.render(script: script, data: [:], allowed: ["run:cat"], host: scoped)
        let submit = try XCTUnwrap(rendered.root.children?.first?.submit)
        let clicked = try await DashboardRuntime.click(script: script, data: [:], allowed: ["run:cat"], host: scoped, handler: submit, secret: secrets.mint(password, scope: "d|mac"))
        XCTAssertEqual(clicked.patch["out"] as? String, password)
        XCTAssertEqual(clicked.patch["code"] as? Int, 0)
    }

    // MARK: S4

    func testEveryWayOfPrintingTheHandleGivesThePlaceholder() async throws {
        let calls = Calls()
        let secrets = DashboardSecrets()
        var scoped = host(calls)
        scoped.takeSecret = { secrets.take($0, scope: "s") }
        let script = """
            export default {
              view(ctx) {
                return Column([SecureField({ onSubmit: (pw) => {
                  ironpet.setData({ pw, text: Text(pw).text, tpl: `${pw}`, str: String(pw), json: JSON.stringify({ pw }) });
                  ironpet.prompt(pw);
                  console.log(pw);
                  ironpet.run("echo", [pw]);
                } })]);
              }
            };
            """
        let allowed: Set<String> = ["run:echo", "prompt"]
        let rendered = try await DashboardRuntime.render(script: script, data: [:], allowed: allowed, host: scoped)
        let submit = try XCTUnwrap(rendered.root.children?.first?.submit)
        let clicked = try await DashboardRuntime.click(script: script, data: [:], allowed: allowed, host: scoped, handler: submit, secret: secrets.mint(password, scope: "s"))
        let saved = String(decoding: try JSONSerialization.data(withJSONObject: clicked.patch), as: UTF8.self)
        XCTAssertFalse(saved.contains("ä$"), saved)
        XCTAssertEqual(clicked.patch["pw"] as? String, "[password]")
        XCTAssertEqual(clicked.patch["text"] as? String, "[password]")
        XCTAssertEqual(clicked.patch["tpl"] as? String, "[password]")
        XCTAssertEqual(clicked.patch["str"] as? String, "[password]")
        XCTAssertEqual(clicked.patch["json"] as? String, "{\"pw\":\"[password]\"}")
        XCTAssertEqual(clicked.effects.first { $0.kind == "prompt" }?.value, "[password]")
        XCTAssertEqual(clicked.logs.count, 1)
        XCTAssertTrue(clicked.logs[0].contains("[password]"))
        XCTAssertFalse(clicked.logs[0].contains("ä$"))
        XCTAssertEqual(calls.plain, [["echo", "[password]"]])
        let next = try await DashboardRuntime.render(script: script, data: clicked.patch, allowed: allowed, host: scoped)
        XCTAssertFalse(String(describing: next.root).contains("ä$"))
    }

    // MARK: S5

    func testAHandleWorksOnceAndOnlyWhereItWasMinted() async throws {
        let calls = Calls()
        let now = Box(Date(timeIntervalSince1970: 1_000))
        let secrets = DashboardSecrets(now: { now.value })
        var scoped = host(calls)
        scoped.takeSecret = { secrets.take($0, scope: "d|mac") }
        let script = """
            export default { view() { return Column([SecureField({ onSubmit: (pw) => {
              const tries = [];
              for (const c of ["echo", "cat", "cat"]) {
                try { ironpet.run(c, [], { stdin: pw }); tries.push("ok"); } catch (e) { tries.push(e.message); }
              }
              try { ironpet.run("cat", [], { stdin: "plain text" }); tries.push("ok"); } catch (e) { tries.push(e.message); }
              ironpet.setData({ tries });
            } })]); } };
            """
        let allowed: Set<String> = ["run:cat"]
        let rendered = try await DashboardRuntime.render(script: script, data: [:], allowed: allowed, host: scoped)
        let submit = try XCTUnwrap(rendered.root.children?.first?.submit)
        let clicked = try await DashboardRuntime.click(script: script, data: [:], allowed: allowed, host: scoped, handler: submit, secret: secrets.mint("x", scope: "d|mac"))
        let tries = try XCTUnwrap(clicked.patch["tries"] as? [String])
        XCTAssertTrue(tries[0].contains("not an approved command"), tries[0])
        XCTAssertEqual(tries[1], "ok", "the handle still works for an approved command")
        XCTAssertEqual(tries[2], "this password was already used or has expired. Ask for it again.")
        XCTAssertEqual(tries[3], "stdin takes the password a SecureField gave its onSubmit")
        XCTAssertEqual(calls.stdin.count, 1)
    }

    func testAnExpiredOrForeignHandleThrowsThroughTheRuntimeAndRunsNothing() async throws {
        let calls = Calls()
        let now = Box(Date(timeIntervalSince1970: 1_000))
        let secrets = DashboardSecrets(now: { now.value })
        var scoped = host(calls)
        scoped.takeSecret = { secrets.take($0, scope: "d|mac") }
        let script = """
            export default { view() { return Column([SecureField({ onSubmit: (pw) => {
              try { ironpet.run("cat", [], { stdin: pw }); ironpet.setData({ r: "ok" }); } catch (e) { ironpet.setData({ r: e.message }); }
            } })]); } };
            """
        let rendered = try await DashboardRuntime.render(script: script, data: [:], allowed: ["run:cat"], host: scoped)
        let submit = try XCTUnwrap(rendered.root.children?.first?.submit)
        let expired = secrets.mint("x", scope: "d|mac")
        now.value = now.value.addingTimeInterval(61)
        for handle in [expired, secrets.mint("y", scope: "other|mac")] {
            let clicked = try await DashboardRuntime.click(script: script, data: [:], allowed: ["run:cat"], host: scoped, handler: submit, secret: handle)
            XCTAssertEqual(clicked.patch["r"] as? String, "this password was already used or has expired. Ask for it again.")
        }
        XCTAssertTrue(calls.stdin.isEmpty)
    }

    func testTheStoreExpiresDiscardsAndScopesHandles() {
        let now = Box(Date(timeIntervalSince1970: 1_000))
        let secrets = DashboardSecrets(now: { now.value })
        let a = secrets.mint("one", scope: "d|mac")
        XCTAssertEqual(a.count, 32)
        XCTAssertNil(secrets.take(a, scope: "d|remote"), "another session")
        XCTAssertNil(secrets.take(a, scope: "e|mac"), "another dashboard")
        XCTAssertEqual(secrets.take(a, scope: "d|mac"), "one")
        XCTAssertNil(secrets.take(a, scope: "d|mac"), "single use")
        let b = secrets.mint("two", scope: "d|mac")
        now.value = now.value.addingTimeInterval(59)
        let c = secrets.mint("three", scope: "d|mac")
        XCTAssertEqual(secrets.take(b, scope: "d|mac"), "two", "59 s old")
        now.value = now.value.addingTimeInterval(61)
        XCTAssertNil(secrets.take(c, scope: "d|mac"), "older than 60 s")
        XCTAssertEqual(secrets.count, 0, "expired entries are pruned")
        let d = secrets.mint("four", scope: "d|mac")
        secrets.discard(scope: "d|mac")
        XCTAssertNil(secrets.take(d, scope: "d|mac"))
        XCTAssertNotEqual(secrets.mint("x", scope: "s"), secrets.mint("x", scope: "s"))
    }

    func testEachClickMintsAFreshHandleSoASecondSubmitStillWorks() async throws {
        let calls = Calls()
        let api = makeAPI(calls)
        let (id, view) = try await open(api, script: objectScript)
        let secure = try field(view, "securefield")
        // A click keeps the handle for no longer than the click, so the second submit mints a new one and still works.
        for _ in 0..<2 {
            let result = try await api.click(DashboardClickRequest(id: id, handler: try XCTUnwrap(secure.submit), secret: "again"))
            XCTAssertNil(result.error)
        }
        XCTAssertEqual(calls.stdin.count, 2)
    }

    // MARK: S7

    func testAnOlderClientNeverGetsAValueOrAnAction() throws {
        let rendered = try DashboardRuntime.decodeRendered(#"{"tree":{"type":"column","children":[{"type":"securefield","value":"x","action":"h0","submit":"h1"}]}}"#, logs: [], allowed: [])
        let node = try XCTUnwrap(rendered.root.children?.first)
        XCTAssertEqual(node.type, "securefield")
        XCTAssertNil(node.value)
        XCTAssertNil(node.action)
        XCTAssertEqual(node.submit, "h1")
    }

    // MARK: S9

    func testEachHandlerTakesOnlyItsOwnKindOfRequest() async throws {
        for script in [objectScript, classScript] {
            let calls = Calls()
            let api = makeAPI(calls)
            let (id, view) = try await open(api, script: script)
            let secure = try XCTUnwrap(try field(view, "securefield").submit)
            let text = try XCTUnwrap(try field(view, "textfield").submit)
            let button = try XCTUnwrap(nodes(try XCTUnwrap(view.root)).first { $0.label == "Plain" }?.action)
            let withValue = try await api.click(DashboardClickRequest(id: id, handler: secure, value: "typed"))
            XCTAssertNotNil(withValue.error, "a value for a secure handler")
            let both = try await api.click(DashboardClickRequest(id: id, handler: secure, value: "a", secret: "b"))
            XCTAssertNotNil(both.error)
            let toText = try await api.click(DashboardClickRequest(id: id, handler: text, secret: password))
            XCTAssertNotNil(toText.error, "a secret for a text field")
            let toButton = try await api.click(DashboardClickRequest(id: id, handler: button, secret: password))
            XCTAssertNotNil(toButton.error, "a secret for a button")
            XCTAssertTrue(calls.stdin.isEmpty)
            XCTAssertNil(api.store.data(id)["typed"])
            XCTAssertNil(api.store.data(id)["clicked"])
            let tooLong = try await api.click(DashboardClickRequest(id: id, handler: secure, secret: String(repeating: "a", count: DashboardSecrets.maxLength + 1)))
            XCTAssertFalse(tooLong.error?.contains("aaaa") ?? false)
            XCTAssertNotNil(tooLong.error)
            api.close(id)
        }
    }

    // MARK: S10

    func testTheRunRowSaysACommandCanReadAPassword() throws {
        let capabilities = DashboardCapabilities(run: ["cat"])
        let plain = try XCTUnwrap(capabilities.rows(newTokens: []).first { $0.kind == "run" })
        XCTAssertEqual(plain.detail, "cat. Runs as you, without a shell.")
        let secure = try XCTUnwrap(capabilities.rows(newTokens: [], takesPasswords: true).first { $0.kind == "run" })
        XCTAssertTrue(secure.detail.hasSuffix("A command can read a password you type in this dashboard."), secure.detail)

        let api = makeAPI(Calls())
        let withField = try api.create(CreateDashboardRequest(title: "A", capabilities: capabilities, script: objectScript))
        let without = try api.create(CreateDashboardRequest(title: "B", capabilities: capabilities, script: "export default { view() { return Text('x'); } };"))
        XCTAssertTrue(try XCTUnwrap(try api.summary(withField.id).capabilities.first).detail.hasSuffix("in this dashboard."))
        XCTAssertEqual(try XCTUnwrap(try api.summary(without.id).capabilities.first).detail, "cat. Runs as you, without a shell.")
    }

    // MARK: S6

    func testNothingOnDiskOrInTheLogsHoldsThePassword() async throws {
        let calls = Calls()
        let api = makeAPI(calls)
        let (id, view) = try await open(api, script: classScript)
        let submit = try XCTUnwrap(try field(view, "securefield").submit)
        let secret = "hunter2-\(UUID().uuidString)-ü🙂"
        let result = try await api.click(DashboardClickRequest(id: id, handler: submit, secret: secret))
        XCTAssertNil(result.error)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains(secret), "the click answer holds the password")
        let after = try await api.view(id)
        let rendered = String(decoding: try JSONEncoder().encode(after), as: UTF8.self)
        XCTAssertFalse(rendered.contains(secret))
        api.close(id)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        XCTAssertFalse(files.isEmpty)
        for file in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let data = try Data(contentsOf: file)
            XCTAssertNil(data.range(of: Data(secret.utf8)), "\(file.lastPathComponent) holds the password")
        }
        XCTAssertEqual(calls.stdin, [Data(secret.utf8)])
    }

    func testTheDescriptionsOfARequestAndAnEventHideThePassword() {
        let request = DashboardClickRequest(id: "d", handler: "h0", secret: "s3cret")
        XCTAssertFalse("\(request)".contains("s3cret"))
        XCTAssertFalse(String(reflecting: request).contains("s3cret"))
        XCTAssertFalse(String(describing: [request]).contains("s3cret"))
        XCTAssertFalse("\(DashboardValueEvent(action: "h0", value: "s3cret", isSubmit: true, isSecret: true))".contains("s3cret"))
        XCTAssertTrue("\(DashboardValueEvent(action: "h0", value: "typed"))".contains("typed"))
    }

    // MARK: S3

    func testTheEventMapsToASecretRequestWithNoValue() {
        let secret = DashboardClickRequest(id: "d", event: DashboardValueEvent(action: "g1h0", value: "pw", isSubmit: true, isSecret: true))
        XCTAssertEqual(secret.secret, "pw")
        XCTAssertNil(secret.value)
        let plain = DashboardClickRequest(id: "d", event: DashboardValueEvent(action: "g1h1", value: "typed"))
        XCTAssertEqual(plain.value, "typed")
        XCTAssertNil(plain.secret)
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }
}
