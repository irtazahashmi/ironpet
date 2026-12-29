import XCTest
@testable import IronPetCore
import IronPetKit

/// #1353: every `/mcp` call answers, with a timeout error when the main thread is busy or a tool hangs, and `memory_search` reads off the main thread.
@MainActor
final class MCPDeadlineTests: XCTestCase {
    /// What `respond` was given and when, guarded by a lock because `respond` runs on whatever thread answers.
    private final class Replies: @unchecked Sendable { // every field is guarded by `lock`, or is a semaphore
        private let lock = NSLock()
        private var stored: [(status: String, body: Data, at: Date)] = []
        let first = DispatchSemaphore(value: 0)

        func add(_ status: String, _ body: Data) {
            lock.lock(); stored.append((status, body, Date())); lock.unlock()
            first.signal()
        }
        var all: [(status: String, body: Data, at: Date)] { lock.lock(); defer { lock.unlock() }; return stored }
        var json: [String: Any]? { all.first.flatMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] } }
    }

    private var database: Database!
    private var tasks: TasksAPI!
    private var memory: MemoryAPI!
    private var services: MemoryMCP.Services!

    override func setUp() async throws {
        try await super.setUp()
        database = try Database(path: nil, migrations: AppMigrations.all)
        tasks = TasksAPI(store: TaskStore(database: database))
        let store = EntityMemoryStore(database: database)
        let made = MemoryMCP.Services(store: store, index: store.index)
        services = made
        memory = MemoryAPI(services: { made })
    }

    private func request(_ message: [String: Any]) throws -> HTTPRequest { try request("/mcp", message) }

    private func request(_ path: String, _ message: [String: Any]) throws -> HTTPRequest {
        HTTPRequest(method: "POST", path: path, headers: [:], body: try JSONSerialization.data(withJSONObject: message))
    }

    private func toolCall(_ name: String, _ arguments: [String: Any] = [:], id: Any = 5) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
    }

    /// Sends the request from a background queue. When `blockMain` is set, the main thread sleeps that long first, and nothing awaits on the
    /// main actor until `respond` ran, so the time recorded is the time the caller got its answer.
    private func send(_ request: HTTPRequest, deadline: TimeInterval, blockMain: TimeInterval = 0,
                      devices: DeviceTools? = nil, settleAfterFirst: TimeInterval = 0.3) async -> (replies: Replies, started: Date) {
        let replies = Replies()
        let started = Date()
        if blockMain > 0 { DispatchQueue.main.async { Thread.sleep(forTimeInterval: blockMain) } }
        let tasks = tasks, memory = memory
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                MCPEndpoint.route(request, automations: { nil }, tasks: { tasks }, memory: { memory }, devices: { devices },
                                  deadlines: MCPDeadlines(quick: deadline, long: deadline), respond: { replies.add($0, $1) })
                _ = replies.first.wait(timeout: .now() + 10)
                Thread.sleep(forTimeInterval: settleAfterFirst) // a second answer would arrive in this time
                done.resume()
            }
        }
        return (replies, started)
    }

    private func resultText(_ json: [String: Any]?) -> String {
        (((json?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    }

    // MARK: S1

    func testMemorySearchTimesOutWithinTheDeadlineWhenTheMainThreadIsBlocked() async throws {
        let (replies, started) = await send(try request(toolCall("memory_search", ["query": "billing"])), deadline: 0.5, blockMain: 3)
        let reply = try XCTUnwrap(replies.all.first)
        XCTAssertLessThan(reply.at.timeIntervalSince(started), 1.5)
        XCTAssertEqual(reply.status, "200 OK")
        let result = try XCTUnwrap(replies.json?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let text = resultText(replies.json)
        XCTAssertTrue(text.contains("timed out"), text)
        XCTAssertTrue(text.contains("0.5 seconds"), text)
        XCTAssertTrue(text.contains("memory_search"), text)
        XCTAssertEqual(replies.json?["id"] as? Int, 5)
        XCTAssertEqual(replies.all.count, 1)
    }

    // MARK: S4

    private func approvalDevice(started: @escaping @Sendable () -> Void, cancelled: @escaping @Sendable (Bool) -> Void) async -> DeviceTools {
        struct Remote: DeviceToolRemote {
            func list() async throws -> DeviceToolList { DeviceToolList(name: "Office PC", node: "node-pc", tools: [RemoteTool(name: "files_read")]) }
            func call(_ name: String, arguments: [String: Any], agent: String?) async throws -> RemoteToolOutcome {
                let request = try JSONDecoder().decode(RemoteToolApprovalRequest.self, from: Data(
                    #"{"id":"a1","tool":"files_read","title":"Read a file","detail":"x","runs_on":"Office PC","label":"Allow"}"#.utf8))
                return .needsApproval(request)
            }
            func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome {
                throw RemoteFailure(status: 404, code: "not_found", message: "none")
            }
        }
        let tools = DeviceTools(asker: { "node-server" }, approver: { _, _, _ in
            started()
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            cancelled(Task.isCancelled)
            return false
        }, targets: { [DeviceToolTarget(id: "11111111-aaaa", name: "Office PC", remote: Remote())] })
        _ = await tools.list()
        return tools
    }

    func testAToolThatWaitsLongerThanTheDeadlineGetsTheTimeoutAndItsWorkIsCancelled() async throws {
        let flag = Replies() // reused as a signal: one `add` per event
        let sawCancel = LockedFlag()
        let devices = await approvalDevice(started: { flag.add("started", Data()) }, cancelled: { sawCancel.set($0); flag.add("cancelled", Data()) })
        let (replies, started) = await send(try request(toolCall("office_pc__files_read")), deadline: 0.5, devices: devices, settleAfterFirst: 0.5)
        let reply = try XCTUnwrap(replies.all.first)
        XCTAssertLessThan(reply.at.timeIntervalSince(started), 1.5)
        XCTAssertEqual((replies.json?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertTrue(resultText(replies.json).contains("office_pc__files_read timed out"), resultText(replies.json))
        XCTAssertEqual(replies.all.count, 1, "respond is called once")
        XCTAssertEqual(flag.all.first?.status, "started")
        // The cancel reaches the sleep at once, so the approver resumes with the flag set.
        XCTAssertEqual(flag.all.map(\.status), ["started", "cancelled"])
        XCTAssertTrue(sawCancel.value, "the suspended work sees Task.isCancelled")
    }

    private final class LockedFlag: @unchecked Sendable { // `flag` is guarded by `lock`
        private let lock = NSLock()
        private var flag = false
        func set(_ value: Bool) { lock.lock(); flag = value; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }

    func testACallThatHadNotStartedBeforeTheDeadlineNeverRunsItsTool() async throws {
        let origin: [String: Any] = ["kind": "email", "ref": "mail:1", "reason": "Ana wrote"]
        let call = toolCall("inbox_add", ["id": "mail:1", "title": "Call Ana", "origin": origin])
        let (replies, _) = await send(try request(call), deadline: 0.5, blockMain: 3)
        XCTAssertTrue(resultText(replies.json).contains("timed out"))
        try await Task.sleep(nanoseconds: 300_000_000) // the main actor is free: a task that was going to run has run
        XCTAssertTrue(tasks.suggestions.isEmpty, "the inbox has no new item")
        XCTAssertEqual(replies.all.count, 1)
    }

    func testACallThatAnswersBeforeTheDeadlineGetsItsResultOnce() async throws {
        let origin: [String: Any] = ["kind": "email", "ref": "mail:1", "reason": "Ana wrote"]
        for path in ["/mcp", MCPEndpoint.jobPath] {
            let call = toolCall("inbox_add", ["id": "mail:\(path)", "title": "Call Ana \(path)", "origin": origin])
            let (replies, _) = await send(try request(path, call), deadline: 5)
            XCTAssertEqual(replies.all.count, 1, path)
            XCTAssertEqual((replies.json?["result"] as? [String: Any])?["isError"] as? Bool, false, resultText(replies.json))
            XCTAssertFalse(resultText(replies.json).contains("timed out"))
        }
        XCTAssertEqual(tasks.suggestions.count, 2)
    }

    func testTheReviewPathHasTheSameDeadline() async throws {
        let (replies, _) = await send(try request(MCPEndpoint.reviewPath, toolCall("memory_search", ["query": "x"])), deadline: 0.3, blockMain: 2)
        XCTAssertTrue(resultText(replies.json).contains("timed out"))
        XCTAssertEqual(replies.all.count, 1)
    }

    // MARK: S5

    func testAListOrInitializeThatTimesOutGetsAJSONRPCErrorWithTheRequestsID() async throws {
        for method in ["tools/list", "initialize"] {
            let (replies, _) = await send(try request(["jsonrpc": "2.0", "id": "abc", "method": method]), deadline: 0.3, blockMain: 2)
            XCTAssertEqual(replies.all.first?.status, "200 OK")
            XCTAssertEqual(replies.json?["id"] as? String, "abc")
            let error = try XCTUnwrap(replies.json?["error"] as? [String: Any], "\(method)")
            XCTAssertEqual(error["code"] as? Int, -32001)
            let message = error["message"] as? String ?? ""
            XCTAssertTrue(message.contains("timed out"), message)
            XCTAssertTrue(message.contains(method), message)
            XCTAssertEqual(replies.all.count, 1)
        }
    }

    func testANotificationAndABadMessageAreAnsweredWithoutTheMainActor() async throws {
        let notification = try request(["jsonrpc": "2.0", "method": "notifications/initialized"])
        let bad = HTTPRequest(method: "POST", path: "/mcp", headers: [:], body: Data("not json".utf8))
        let noMethod = try request(["jsonrpc": "2.0", "id": 1])
        let (accepted, started) = await send(notification, deadline: 30, blockMain: 1.5, settleAfterFirst: 0)
        XCTAssertEqual(accepted.all.first?.status, "202 Accepted")
        XCTAssertEqual(accepted.all.first?.body, Data())
        XCTAssertLessThan(try XCTUnwrap(accepted.all.first).at.timeIntervalSince(started), 1)
        for message in [bad, noMethod] {
            let (replies, _) = await send(message, deadline: 30, settleAfterFirst: 0)
            XCTAssertEqual(replies.all.first?.status, "400 Bad Request")
            XCTAssertEqual(((replies.json?["error"] as? [String: Any])?["message"]) as? String, "parse error")
            XCTAssertTrue(replies.json?["id"] is NSNull)
        }
    }

    // MARK: S7

    func testOnlyReadOnlyToolsGetTheQuickDeadline() async throws {
        let deadlines = MCPDeadlines.standard
        XCTAssertEqual(deadlines.quick, 30)
        XCTAssertEqual(deadlines.long, 110)
        func seconds(_ method: String, _ tool: String? = nil) -> TimeInterval {
            var message: [String: Any] = ["method": method]
            if let tool { message["params"] = ["name": tool] }
            return deadlines.seconds(for: message)
        }
        for name in ["memory_search", "inbox_get", "get"] { XCTAssertEqual(seconds("tools/call", name), 30, name) }
        for name in ["apps_call", "desktop_press", "settings_set", "mac__shell_run", "inbox_add"] { XCTAssertEqual(seconds("tools/call", name), 110, name) }
        XCTAssertEqual(seconds("tools/list"), 110)
        XCTAssertEqual(seconds("initialize"), 30)
        XCTAssertEqual(seconds("ping"), 30)
        XCTAssertTrue(MCPEndpoint.quickTools.contains(RecordMCP.name))
        XCTAssertTrue(MCPEndpoint.quickTools.isSuperset(of: MCPEndpoint.reviewTools))
        XCTAssertLessThan(deadlines.long, AutomationCLI.requestTimeout, "the app answers before the bridge gives up")
    }

    // MARK: S6

    func testTheBridgeNamesItsOwnTimeoutAndStillSaysWhenTheAppIsNotRunning() async throws {
        let timedOut = try XCTUnwrap(AutomationCLI.bridgeFailureReply(.timedOut, id: 9))
        let error = try XCTUnwrap(timedOut["error"] as? [String: Any])
        let message = error["message"] as? String ?? ""
        XCTAssertEqual(timedOut["id"] as? Int, 9)
        XCTAssertTrue(message.contains("timed out"), message)
        XCTAssertTrue(message.contains("120 seconds"), message)
        XCTAssertFalse(message.contains("not running"), message)
        let notRunning = try XCTUnwrap(AutomationCLI.bridgeFailureReply(.notRunning, id: "x"))
        XCTAssertEqual((notRunning["error"] as? [String: Any])?["message"] as? String, "ironpet is not running")
        XCTAssertNil(AutomationCLI.bridgeFailureReply(.answered(status: 200, body: Data()), id: 1))
    }

    // MARK: S2

    private func seed(_ count: Int) -> MemoryIndex {
        let index = services.index!
        for i in 0..<count {
            index.indexClaim(Int64(i + 1), title: "Page \(i)", text: "Billing migration step \(i) with invoice number \(i * 7)",
                             at: Date(timeIntervalSince1970: 1_795_000_000 + Double(i) * 60))
        }
        return index
    }

    func testMemorySearchReadsOffTheMainThreadAndGivesTheSameHits() async throws {
        _ = seed(300)
        for args in [["query": "billing invoice"], ["query": "billing invoice", "tokenBudget": 400], ["query": "migration", "limit": 5]] as [[String: Any]] {
            let expected = MemoryMCP.call("memory_search", args, services: services)
            var actual: Result<Any, MemoryMCP.Failure>?
            let calls = await MainThreadIOProbe.record { actual = await memory.searchTool(args) }
            XCTAssertTrue(calls.isEmpty, "\(args): \(calls)")
            let want = try XCTUnwrap(try expected.get() as? [String: Any])
            let got = try XCTUnwrap(try XCTUnwrap(actual).get() as? [String: Any])
            XCTAssertGreaterThan(want["count"] as? Int ?? 0, 0, "\(args)")
            XCTAssertEqual(NSDictionary(dictionary: got), NSDictionary(dictionary: want), "\(args)")
        }
    }

    func testMemorySearchKeepsItsArgumentErrors() async throws {
        for (args, message) in [(["query": " "], "query is required"), (["query": "a", "tokenBudget": 0], "tokenBudget must be positive"),
                                (["query": "a", "kinds": ["x"]], "unknown kinds: x")] as [([String: Any], String)] {
            guard case .failure(let failure) = await memory.searchTool(args) else { return XCTFail("\(args)") }
            XCTAssertEqual(failure.message, message)
        }
    }
}
