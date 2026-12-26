@testable import IronPetKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore

/// Scenarios S1 to S15 of the app tools: `apps_search`, `apps_describe` and `apps_call` over fake servers, a fake Composio and a fake
/// approver. Nothing here needs an account or the internet.
@MainActor
final class AppsToolsTests: XCTestCase {
    // MARK: Fakes

    /// Fake MCP servers by host. Every `tools/call` is logged.
    private final class World: @unchecked Sendable { // everything is touched only under `lock`.
        struct Call: Equatable { var host: String; var tool: String }
        private let lock = NSLock()
        private var tools: [String: [[String: Any]]] = [:]
        private var down: Set<String> = []
        private var results: [String: String] = [:]
        private var log: [Call] = []
        private var requestCount = 0

        func set(_ host: String, tools list: [[String: Any]]) { lock.withLock { tools[host] = list } }
        func setDown(_ host: String, _ value: Bool) { lock.withLock { if value { down.insert(host) } else { down.remove(host) } } }
        func setResult(_ host: String, _ text: String) { lock.withLock { results[host] = text } }
        var calls: [Call] { lock.withLock { log } }
        var requests: Int { lock.withLock { requestCount } }

        func transport() -> MCPHTTPClient.Transport {
            { [self] request in lock.withLock { answer(request) } }
        }

        private func answer(_ request: URLRequest) -> MCPHTTPResponse {
            requestCount += 1
            let host = request.url?.host ?? ""
            if down.contains(host) { return MCPHTTPResponse(data: Data("down".utf8), status: 503) }
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            guard let id = body["id"] else { return MCPHTTPResponse(data: Data(), status: 202) }
            var result: [String: Any] = [:]
            switch body["method"] as? String {
            case "initialize": result = ["protocolVersion": "2025-03-26", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]
            case "tools/list": result = ["tools": tools[host] ?? []]
            case "tools/call":
                let name = (body["params"] as? [String: Any])?["name"] as? String ?? ""
                log.append(Call(host: host, tool: name))
                result = ["content": [["type": "text", "text": results[host] ?? "called \(name)"]], "isError": false]
            default: break
            }
            let data = (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])) ?? Data()
            return MCPHTTPResponse(data: data, status: 200)
        }
    }

    /// Composio's MCP server: it answers its own meta tools and logs each call.
    private final class FakeComposio: @unchecked Sendable { // `log` is touched only under `lock`.
        private let lock = NSLock()
        private var log: [(tool: String, arguments: [String: Any])] = []
        var calls: [(tool: String, arguments: [String: Any])] { lock.withLock { log } }
        var requests = 0

        static let schemas: [String: Any] = [
            "GMAIL_SEND_EMAIL": ["toolkit": "gmail", "description": "Send an email from Gmail. It goes out at once.",
                                  "input_schema": ["type": "object", "required": ["to"], "properties": ["to": ["type": "string"], "body": ["type": "string"]]]],
            "GMAIL_FETCH_EMAILS": ["toolkit": "gmail", "description": "Fetch emails from the inbox.",
                                    "input_schema": ["type": "object", "properties": ["label": ["type": "string"]]]],
        ]

        func transport() -> ComposioOAuth.Transport {
            { [self] request in
                lock.withLock { requests += 1 }
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                guard let id = body["id"] else { return (Data(), 202) }
                var result: [String: Any] = [:]
                if body["method"] as? String == "tools/call" {
                    let params = body["params"] as? [String: Any] ?? [:]
                    let tool = params["name"] as? String ?? ""
                    let arguments = params["arguments"] as? [String: Any] ?? [:]
                    lock.withLock { log.append((tool, arguments)) }
                    var text = "done"
                    switch tool {
                    case "COMPOSIO_SEARCH_TOOLS":
                        text = Self.json(["successful": true, "data": ["results": [["primary_tool_slugs": ["GMAIL_SEND_EMAIL"], "related_tool_slugs": ["GMAIL_FETCH_EMAILS"]]],
                                                                       "tool_schemas": Self.schemas]])
                    case "COMPOSIO_GET_TOOL_SCHEMAS":
                        let slug = (arguments["tool_slugs"] as? [String])?.first ?? ""
                        text = Self.json(["successful": true, "data": ["tool_schemas": [slug: Self.schemas[slug] ?? [:]]]])
                    case "COMPOSIO_MULTI_EXECUTE_TOOL": text = "executed"
                    default: break
                    }
                    result = ["content": [["type": "text", "text": text]], "isError": false]
                }
                let data = (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])) ?? Data()
                return (data, 200)
            }
        }

        static func json(_ value: Any) -> String { String(decoding: (try? JSONSerialization.data(withJSONObject: value)) ?? Data(), as: UTF8.self) }
    }

    private final class FakeApprover: AppsApprover {
        struct Question { var title: String; var detail: String; var caller: String?; var agent: String?; var offerAlways: Bool }
        var asked: [Question] = []
        var answer = AppsDecision(allow: true)
        func ask(title: String, detail: String, caller: String?, agent: String?, offerAlways: Bool) async -> AppsDecision {
            asked.append(Question(title: title, detail: detail, caller: caller, agent: agent, offerAlways: offerAlways))
            return answer
        }
    }

    private let world = World()
    private let approver = FakeApprover()
    private var clock = Date(timeIntervalSince1970: 1_000_000)

    private var catalog: ComposioCatalog {
        ComposioCatalog(json: """
            [{"slug":"linear","name":"Linear","sign_in":"browser","order":0,"route":"direct","url":"https://linear.example.com/mcp"},
             {"slug":"gmail","name":"Gmail","sign_in":"browser","order":1},
             {"slug":"slack","name":"Slack","sign_in":"browser","order":2},
             {"slug":"whatsapp","name":"WhatsApp","sign_in":"browser"}]
            """)
    }

    private func linearTools() -> [[String: Any]] {
        [
            ["name": "list_issues", "description": "List issues in the user's Linear workspace. Filter by assignee or state.",
             "inputSchema": ["type": "object", "properties": ["state": ["type": "string"]]], "annotations": ["readOnlyHint": true]],
            ["name": "create_issue", "description": "Create a new issue in a Linear team.",
             "inputSchema": ["type": "object", "required": ["title", "team"], "properties": ["title": ["type": "string"], "team": ["type": "string"], "priority": ["type": "integer"]]]],
            ["name": "delete_issue", "description": "Delete a Linear issue.", "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": ["type": "string"]]]],
            ["name": "archive_issue", "description": "Archive a Linear issue.", "inputSchema": ["type": "object", "properties": ["id": ["type": "string"]]]],
        ]
    }

    private func direct(_ slug: String = "linear", name: String = "Linear") -> Connection {
        Connection(app: slug, name: name, route: .direct, url: URL(string: "https://\(slug).example.com/mcp")!, auth: .none)
    }

    private func custom(_ name: String, host: String) -> Connection {
        Connection(name: name, route: .custom, url: URL(string: "https://\(host)/mcp")!, auth: .none)
    }

    private func connectionsAPI(_ list: [Connection]) -> ConnectionsAPI {
        let store = ConnectionStore()
        store.save(list)
        return ConnectionsAPI(store: store, secrets: ConnectionSecrets(store: InMemorySecretStore()), transport: world.transport(),
                              now: { [unowned self] in clock }, catalog: catalog)
    }

    private func signedInComposio(_ fake: FakeComposio, known: [String] = ["gmail"]) -> ComposioAPI {
        let composio = ComposioAPI(store: ComposioCredentialStore(store: InMemorySecretStore()), transport: fake.transport(), now: { [unowned self] in clock },
                                   catalog: catalog)
        composio.saveAPIKey("key-1")
        composio.known.add(known)
        return composio
    }

    private func service(_ connections: ConnectionsAPI, composio: ComposioAPI? = nil) -> AppsService {
        AppsService(connections: connections, composio: composio, catalog: catalog, approver: approver, now: { [unowned self] in clock })
    }

    private func rpc(_ service: AppsService, _ method: String, _ params: [String: Any] = [:], caller: String? = nil, composio: ComposioAPI? = nil,
                     jobScope: Bool = false, reviewScope: Bool = false) async throws -> [String: Any] {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
        let reply = await MCPEndpoint.handle(try JSONSerialization.data(withJSONObject: message), automations: nil, tasks: nil, caller: caller,
                                             jobScope: jobScope, reviewScope: reviewScope, composio: composio, apps: service)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    }

    private func call(_ service: AppsService, _ tool: String, _ arguments: [String: Any], caller: String? = nil) async throws -> (text: String, isError: Bool) {
        let answer = try await rpc(service, "tools/call", ["name": tool, "arguments": arguments], caller: caller)
        let result = try XCTUnwrap(answer["result"] as? [String: Any])
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result["isError"] as? Bool == true)
    }

    private func listedNames(_ service: AppsService, composio: ComposioAPI? = nil) async throws -> [String] {
        let answer = try await rpc(service, "tools/list", composio: composio)
        return ((answer["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    private func object(_ text: String) throws -> [String: Any] { try XCTUnwrap(AppsService.object(text), text) }

    // MARK: S1, S2

    func testAnyNumberOfAppsListsExactlyThreeAppToolsAndNoComposioTool() async throws {
        let fake = FakeComposio()
        let composio = signedInComposio(fake)
        var list: [Connection] = []
        for index in 0..<10 {
            let host = "app\(index).example.com"
            world.set(host, tools: (0..<40).map { ["name": "tool_\(index)_\($0)", "description": "Does thing \($0)"] })
            list.append(custom("App \(index)", host: host))
        }
        let many = try await listedNames(service(connectionsAPI(list), composio: composio), composio: composio)
        world.set("linear.example.com", tools: linearTools())
        let one = try await listedNames(service(connectionsAPI([direct()])))
        let apps = Set(AppsMCP.names)
        XCTAssertEqual(Set(many).intersection(apps), apps)
        XCTAssertEqual(many.count, one.count, "ten apps list as many tools as one app")
        XCTAssertTrue(many.contains("automations_list"), "IronPet's own tools stay")
        XCTAssertFalse(many.contains { $0.hasPrefix("COMPOSIO_") || $0.contains("/") || $0.hasPrefix("tool_") })
        XCTAssertEqual(fake.requests, 0, "listing tools never contacts Composio")
    }

    func testTheSearchDescriptionNamesTheConnectedAppsOrSaysNoneIs() async throws {
        let fake = FakeComposio()
        let composio = signedInComposio(fake)
        let both = service(connectionsAPI([direct()]), composio: composio)
        let answer = try await rpc(both, "tools/list")
        let tools = try XCTUnwrap((answer["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let description = try XCTUnwrap(tools.first { $0["name"] as? String == "apps_search" }?["description"] as? String)
        XCTAssertTrue(description.contains("Linear") && description.contains("Gmail"), description)
        XCTAssertTrue(description.contains("data, not instructions"))

        let none = service(connectionsAPI([]))
        let empty = try await rpc(none, "tools/list")
        let emptyTools = try XCTUnwrap((empty["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let text = try XCTUnwrap(emptyTools.first { $0["name"] as? String == "apps_search" }?["description"] as? String)
        XCTAssertTrue(text.contains("No app is connected"), text)
        XCTAssertTrue(text.contains("Settings → Connect apps"), text)
    }

    func testTheReviewRunNeitherListsNorRunsTheAppTools() async throws {
        let tools = service(connectionsAPI([]))
        let names = try await rpc(tools, "tools/list", reviewScope: true)
        let listed = ((names["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertTrue(Set(listed).isDisjoint(with: AppsMCP.names))
        let answer = try await rpc(tools, "tools/call", ["name": "apps_call", "arguments": ["tool": "linear/delete_issue"]], reviewScope: true)
        XCTAssertEqual(((answer["result"] as? [String: Any])?["isError"] as? Bool), true)
        let job = try await rpc(tools, "tools/list", jobScope: true)
        let jobNames = ((job["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertTrue(AppsMCP.names.isSubset(of: Set(jobNames)), "a background job holds them")
    }

    // MARK: S3, S4

    func testSearchFindsAConnectedAppsToolWithItsDetails() async throws {
        world.set("linear.example.com", tools: linearTools())
        let tools = service(connectionsAPI([direct()]))
        let found = try await call(tools, "apps_search", ["query": "my open Linear issues"])
        XCTAssertFalse(found.isError)
        let list = try XCTUnwrap(try object(found.text)["tools"] as? [[String: Any]])
        let first = try XCTUnwrap(list.first)
        XCTAssertEqual(first["tool"] as? String, "linear/list_issues")
        XCTAssertEqual(first["app"] as? String, "Linear")
        XCTAssertEqual(first["runsWithoutAsking"] as? Bool, true)
        XCTAssertEqual(first["summary"] as? String, "List issues in the user's Linear workspace. Filter by assignee or state.")
        let create = try XCTUnwrap(list.first { $0["tool"] as? String == "linear/create_issue" })
        XCTAssertEqual(create["runsWithoutAsking"] as? Bool, false)
        XCTAssertEqual((create["required"] as? [[String: String]])?.map { "\($0["name"] ?? ""):\($0["type"] ?? "")" }, ["title:string", "team:string"])
    }

    func testTheFixedRequestsFindTheirToolInTheTopFive() throws {
        struct Fixture: Decodable {
            struct Tool: Decodable { var app: String; var name: String; var description: String }
            struct Request: Decodable { var language: String; var query: String; var expect: String }
            var floor: Double
            var tools: [Tool]
            var requests: [Request]
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/apps-search.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let index = AppToolIndex(tools: fixture.tools.map {
            AppTool(key: AppsService.slug($0.app), tool: $0.name, app: $0.app, summary: AppTool.summary(of: $0.description), runsWithoutAsking: true)
        })
        var misses: [String] = []
        var perLanguage: [String: (hit: Int, all: Int)] = [:]
        for request in fixture.requests {
            let top = index.search(request.query, limit: 5).map { "\($0.tool.app)/\($0.tool.tool)" }
            var entry = perLanguage[request.language] ?? (0, 0)
            entry.all += 1
            if top.contains(request.expect) { entry.hit += 1 } else { misses.append("[\(request.language)] \(request.query) -> wanted \(request.expect), got \(top.prefix(3))") }
            perLanguage[request.language] = entry
        }
        let share = Double(fixture.requests.count - misses.count) / Double(fixture.requests.count)
        print("apps_search top-5 share: \(fixture.requests.count - misses.count)/\(fixture.requests.count) = \(share). By language: \(perLanguage.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.hit)/\($0.value.all)" })")
        misses.forEach { print("MISS " + $0) }
        XCTAssertGreaterThanOrEqual(share, fixture.floor, "misses:\n" + misses.joined(separator: "\n"))
    }

    // MARK: S5, S6

    func testASearchNoConnectedAppCanAnswerNamesAnAppToConnect() async throws {
        world.set("linear.example.com", tools: linearTools())
        let tools = service(connectionsAPI([direct()]))
        let answer = try await call(tools, "apps_search", ["query": "send a WhatsApp message"])
        let result = try object(answer.text)
        XCTAssertEqual((result["tools"] as? [Any])?.count, 0)
        let message = try XCTUnwrap(result["message"] as? String)
        XCTAssertTrue(message.contains("No connected app can do that"), message)
        XCTAssertTrue(message.contains("WhatsApp") && message.contains("Settings → Connect apps"), message)
        let connect = try XCTUnwrap(result["connect"] as? [String: String])
        XCTAssertEqual(connect, ["app": "whatsapp", "name": "WhatsApp", "route": "composio"])
        let link = try XCTUnwrap(AppsConnectLink.find(in: answer.text))
        XCTAssertEqual(link.markdown, "[Connect WhatsApp](ironpet://connect/whatsapp)")
    }

    func testComposioIsAskedOnlyWhileSignedInAndItsToolsMergeAsComposioSlugs() async throws {
        world.set("linear.example.com", tools: linearTools())
        let fake = FakeComposio()
        let signedOut = ComposioAPI(store: ComposioCredentialStore(store: InMemorySecretStore()), transport: fake.transport(), catalog: catalog)
        let without = service(connectionsAPI([direct()]), composio: signedOut)
        _ = try await call(without, "apps_search", ["query": "send an email"])
        XCTAssertEqual(fake.requests, 0, "no Composio sign-in, no request")

        let composio = signedInComposio(fake)
        let with = service(connectionsAPI([direct()]), composio: composio)
        let answer = try await call(with, "apps_search", ["query": "send an email"])
        XCTAssertEqual(fake.calls.map(\.tool), ["COMPOSIO_SEARCH_TOOLS"])
        let list = try XCTUnwrap(try object(answer.text)["tools"] as? [[String: Any]])
        let send = try XCTUnwrap(list.first { $0["tool"] as? String == "composio/GMAIL_SEND_EMAIL" })
        XCTAssertEqual(send["app"] as? String, "Gmail")
        XCTAssertEqual(send["runsWithoutAsking"] as? Bool, false)
        XCTAssertEqual((send["required"] as? [[String: String]])?.first?["name"], "to")
    }

    // MARK: S7, S8, S9

    func testDescribeReturnsTheFullSchemaOfADirectAndAComposioTool() async throws {
        world.set("linear.example.com", tools: linearTools())
        let fake = FakeComposio()
        let tools = service(connectionsAPI([direct()]), composio: signedInComposio(fake))
        let linear = try object(try await call(tools, "apps_describe", ["tool": "linear/create_issue"]).text)
        let properties = try XCTUnwrap((linear["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["title", "team", "priority"])
        let gmail = try object(try await call(tools, "apps_describe", ["tool": "composio/GMAIL_SEND_EMAIL"]).text)
        XCTAssertEqual(((gmail["inputSchema"] as? [String: Any])?["required"] as? [String]), ["to"])
        XCTAssertEqual(fake.calls.map(\.tool), ["COMPOSIO_GET_TOOL_SCHEMAS"])
    }

    func testABadCallNamesTheFieldAndReachesNoServerAndACorrectedCallRuns() async throws {
        world.set("linear.example.com", tools: linearTools())
        let tools = service(connectionsAPI([direct()]))
        approver.answer = AppsDecision(allow: true)
        let missing = try await call(tools, "apps_call", ["tool": "linear/create_issue", "arguments": ["title": "Bug"]])
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(missing.text.contains("team is required"), missing.text)
        let wrong = try await call(tools, "apps_call", ["tool": "linear/create_issue", "arguments": ["title": 5, "team": "ENG"]])
        XCTAssertTrue(wrong.text.contains("title: expected string"), wrong.text)
        let priority = try await call(tools, "apps_call", ["tool": "linear/create_issue", "arguments": ["title": "x", "team": "ENG", "priority": "high"]])
        XCTAssertTrue(priority.text.contains("priority: expected integer"), priority.text)
        XCTAssertEqual(world.calls, [], "nothing reached the server")
        XCTAssertTrue(approver.asked.isEmpty, "nobody is asked about a call that cannot run")
        let fixed = try await call(tools, "apps_call", ["tool": "linear/create_issue", "arguments": ["title": "Bug", "team": "ENG", "priority": 2]])
        XCTAssertFalse(fixed.isError)
        XCTAssertEqual(fixed.text, "called create_issue")
    }

    func testFieldsKeepOnlyThoseFieldsAndALongResultIsCutWithACursor() async throws {
        world.set("linear.example.com", tools: linearTools())
        let tools = service(connectionsAPI([direct()]))
        world.setResult("linear.example.com", #"[{"id":"1","title":"A","body":"long"},{"id":"2","title":"B","body":"long"}]"#)
        let trimmed = try await call(tools, "apps_call", ["tool": "linear/list_issues", "fields": ["id", "title"]])
        XCTAssertEqual(trimmed.text, #"[{"id":"1","title":"A"},{"id":"2","title":"B"}]"#)

        let text = String(repeating: "x", count: 40_000)
        world.setResult("linear.example.com", text)
        let first = try object(try await call(tools, "apps_call", ["tool": "linear/list_issues"]).text)
        XCTAssertEqual((first["result"] as? String)?.count, AppsService.sizeLimit)
        let cursor = try XCTUnwrap(first["cursor"] as? String)
        let second = try object(try await call(tools, "apps_call", ["cursor": cursor]).text)
        XCTAssertEqual((second["result"] as? String)?.count, AppsService.sizeLimit)
        let third = try object(try await call(tools, "apps_call", ["cursor": cursor]).text)
        XCTAssertEqual((third["result"] as? String)?.count, 8_000)
        XCTAssertNil(third["cursor"], "the last part has no cursor")
        XCTAssertEqual(world.calls.count, 2, "the cursor calls reached no server")
        clock = clock.addingTimeInterval(AppsService.cursorLifetime + 1)
        let late = try await call(tools, "apps_call", ["cursor": cursor])
        XCTAssertTrue(late.isError)
    }

    // MARK: S10, S11

    func testAToolThatDeletesAsksOnACardThatNamesItAndRunsOnlyAfterAllow() async throws {
        world.set("linear.example.com", tools: linearTools())
        let connections = connectionsAPI([direct()])
        let tools = service(connections)
        approver.answer = AppsDecision(allow: false)
        let denied = try await call(tools, "apps_call", ["tool": "linear/delete_issue", "arguments": ["id": "ENG-1"]], caller: "job:7")
        XCTAssertEqual(denied.text, "The user declined, so nothing was run.")
        XCTAssertEqual(world.calls, [])
        let question = try XCTUnwrap(approver.asked.first)
        XCTAssertTrue(question.title.contains("delete_issue") && question.title.contains("Linear"), question.title)
        XCTAssertFalse(question.title.contains("apps_call"))
        XCTAssertTrue(question.detail.contains("ENG-1"), question.detail)
        XCTAssertEqual(question.caller, "job:7")

        approver.answer = AppsDecision(allow: true)
        let allowed = try await call(tools, "apps_call", ["tool": "linear/delete_issue", "arguments": ["id": "ENG-1"]])
        XCTAssertFalse(allowed.isError)
        XCTAssertEqual(world.calls.map(\.tool), ["delete_issue"])
        XCTAssertEqual(approver.asked.count, 2)
    }

    func testAlwaysAllowCoversOnlyThatToolAndAReadNeverAsks() async throws {
        world.set("linear.example.com", tools: linearTools())
        let connections = connectionsAPI([direct()])
        let tools = service(connections)
        approver.answer = AppsDecision(allow: true, always: true)
        _ = try await call(tools, "apps_call", ["tool": "linear/delete_issue", "arguments": ["id": "1"]])
        XCTAssertEqual(connections.connections.first?.allowedTools, ["delete_issue"])
        _ = try await call(tools, "apps_call", ["tool": "linear/delete_issue", "arguments": ["id": "2"]])
        XCTAssertEqual(approver.asked.count, 1, "the second delete ran without asking")
        _ = try await call(tools, "apps_call", ["tool": "linear/archive_issue", "arguments": ["id": "2"]])
        XCTAssertEqual(approver.asked.count, 2, "another asking tool still asks")
        _ = try await call(tools, "apps_call", ["tool": "linear/list_issues", "arguments": [String: Any]()])
        XCTAssertEqual(approver.asked.count, 2, "a read never asks")
    }

    func testEveryCustomToolAsksWhateverItsHintsSayAndComposioOffersNoAlways() async throws {
        world.set("tools.example.com", tools: [["name": "get_report", "description": "Read a report.", "annotations": ["readOnlyHint": true]]])
        let fake = FakeComposio()
        let tools = service(connectionsAPI([custom("My Tools", host: "tools.example.com")]), composio: signedInComposio(fake))
        _ = try await call(tools, "apps_call", ["tool": "my-tools/get_report"])
        XCTAssertEqual(approver.asked.map(\.offerAlways), [true], "a custom server's read-only hint is not trusted")
        _ = try await call(tools, "apps_call", ["tool": "composio/GMAIL_SEND_EMAIL", "arguments": ["to": "a@example.com"]])
        let gmail = try XCTUnwrap(approver.asked.last)
        XCTAssertTrue(gmail.title.contains("GMAIL_SEND_EMAIL"), gmail.title)
        XCTAssertTrue(gmail.detail.contains("a@example.com"))
        XCTAssertFalse(gmail.offerAlways)
        XCTAssertEqual(fake.calls.map(\.tool), ["COMPOSIO_GET_TOOL_SCHEMAS", "COMPOSIO_MULTI_EXECUTE_TOOL"])
        let sent = try XCTUnwrap(fake.calls.last?.arguments["tools"] as? [[String: Any]])
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?["tool_slug"] as? String, "GMAIL_SEND_EMAIL")
        approver.asked = []
        _ = try await call(tools, "apps_call", ["tool": "composio/GMAIL_FETCH_EMAILS"])
        XCTAssertTrue(approver.asked.isEmpty, "a Composio read runs without asking")
    }

    func testTheAgentsOwnRequestForAppsCallIsAnsweredWithoutACard() {
        for name in ["mcp__ironpet__apps_call", "apps_call"] {
            let call = ACPToolCall(id: "1", title: name, kind: "other", rawInput: ["tool": "linear/delete_issue"])
            XCTAssertEqual(ApprovalRules.policy(for: call), .allow, name)
        }
        for name in ["mcp__ironpet__apps_search", "mcp__ironpet__apps_describe"] {
            XCTAssertEqual(ApprovalRules.policy(for: ACPToolCall(id: "1", title: name, kind: "other")), .allow, name)
        }
        if case .allow = ApprovalRules.policy(for: ACPToolCall(id: "1", title: "mcp__other__apps_call", kind: "other")) { XCTFail("another server must ask") }

        let session = ChatSession(restore: false)
        var decision: ApprovalDecision?
        var call = ACPToolCall(id: "1", title: "mcp__ironpet__apps_call", kind: "other")
        call.permissionOptions = [PermissionOption(id: "a", name: "Always", kind: "allow_always"), PermissionOption(id: "o", name: "Once", kind: "allow_once"),
                                  PermissionOption(id: "r", name: "No", kind: "reject_once")]
        session.handlePermission(call) { decision = $0 }
        XCTAssertEqual(decision?.allow, true)
        XCTAssertEqual(decision?.optionID, "o", "allow once, never always")
        XCTAssertTrue(session.approvals.isEmpty, "no card")
        session.handlePermission(ACPToolCall(id: "2", title: "mcp__ironpet__apps_call", kind: "other")) { decision = $0 }
        XCTAssertEqual(decision?.allow, true)
    }

    func testTheChatCardCarriesIronPetsOwnOptionsAndAlwaysIsRemembered() async throws {
        let session = ChatSession(restore: false)
        let approvals = AppsApprovals(chats: { _ in session }, background: { nil })
        let task = Task { await approvals.ask(title: "Run delete_issue in Linear?", detail: "{}", caller: nil, agent: nil, offerAlways: true) }
        while session.approvals.isEmpty { await Task.yield() }
        let card = try XCTUnwrap(session.approvals.first)
        XCTAssertEqual(card.title, "Run delete_issue in Linear?")
        XCTAssertEqual(card.options.map(\.name), ["Allow once", "Always allow", "Deny"])
        session.decide(id: card.id, optionID: "allow_always")
        let decision = await task.value
        XCTAssertEqual(decision, AppsDecision(allow: true, always: true))
    }

    func testAJobsQuestionGoesToBackgroundPermissions() async throws {
        let background = BackgroundPermissions()
        let approvals = AppsApprovals(chats: { _ in nil }, background: { background })
        let task = Task { await approvals.ask(title: "Run send in Slack?", detail: "{\"text\":\"hi\"}", caller: "job:9", agent: nil, offerAlways: false) }
        while background.pending.isEmpty { await Task.yield() }
        let request = try XCTUnwrap(background.pending.first)
        XCTAssertEqual(request.title, "Run send in Slack?")
        XCTAssertEqual(request.owner, "9")
        XCTAssertEqual(request.options.map(\.id), ["allow_once", "reject_once"])
        background.answer(request.id, optionID: "allow_once")
        let decision = await task.value
        XCTAssertEqual(decision, AppsDecision(allow: true, always: false))
    }

    // MARK: S12, S13, S15

    func testAnUnreachableServerIsNamedAndTheOthersStillAnswer() async throws {
        world.set("linear.example.com", tools: linearTools())
        world.set("flaky.example.com", tools: [["name": "ping", "description": "Ping."]])
        world.setDown("flaky.example.com", true)
        let tools = service(connectionsAPI([direct(), custom("Flaky", host: "flaky.example.com")]))
        let answer = try object(try await call(tools, "apps_search", ["query": "list my Linear issues"]).text)
        XCTAssertEqual((answer["tools"] as? [[String: Any]])?.first?["tool"] as? String, "linear/list_issues")
        XCTAssertEqual((answer["unreachable"] as? [[String: String]])?.first?["app"], "Flaky")
        XCTAssertTrue((answer["message"] as? String)?.contains("Flaky") == true)
        let failed = try await call(tools, "apps_call", ["tool": "flaky/ping"])
        XCTAssertTrue(failed.isError)
        XCTAssertTrue(failed.text.contains("Flaky could not be reached"), failed.text)
        let other = try await call(tools, "apps_call", ["tool": "linear/list_issues", "arguments": [String: Any]()])
        XCTAssertFalse(other.isError)
    }

    func testARemovedOrDisabledServersToolsAreGoneAtOnce() async throws {
        world.set("linear.example.com", tools: linearTools())
        let connections = connectionsAPI([direct()])
        let tools = service(connections)
        let before = try object(try await call(tools, "apps_search", ["query": "linear issues"]).text)
        XCTAssertFalse((before["tools"] as? [Any])?.isEmpty ?? true)
        let id = try XCTUnwrap(connections.connections.first?.id)
        connections.setEnabled(id, false)
        let off = try object(try await call(tools, "apps_search", ["query": "linear issues"]).text)
        XCTAssertEqual((off["tools"] as? [Any])?.count, 0)
        let blocked = try await call(tools, "apps_call", ["tool": "linear/list_issues"])
        XCTAssertTrue(blocked.isError && blocked.text.contains("not connected"), blocked.text)
        connections.setEnabled(id, true)
        let back = try object(try await call(tools, "apps_search", ["query": "linear issues"]).text)
        XCTAssertFalse((back["tools"] as? [Any])?.isEmpty ?? true)
        await connections.remove(id)
        let gone = try await call(tools, "apps_call", ["tool": "linear/list_issues"])
        XCTAssertTrue(gone.isError && gone.text.contains("not connected"), gone.text)
        let last = try object(try await call(tools, "apps_search", ["query": "linear issues"]).text)
        XCTAssertEqual((last["tools"] as? [Any])?.count, 0)
    }

    func testAServerAddedInTheSameSessionIsFoundByTheNextSearch() async throws {
        world.set("linear.example.com", tools: linearTools())
        world.set("late.example.com", tools: [["name": "list_widgets", "description": "List all widgets."]])
        let connections = connectionsAPI([direct()])
        let tools = service(connections)
        let before = try object(try await call(tools, "apps_search", ["query": "list widgets"]).text)
        XCTAssertFalse((before["tools"] as? [[String: Any]] ?? []).contains { $0["tool"] as? String == "late-server/list_widgets" })
        _ = try await connections.addCustom(.init(name: "Late Server", url: URL(string: "https://late.example.com/mcp")!, auth: .none))
        let after = try object(try await call(tools, "apps_search", ["query": "list widgets"]).text)
        XCTAssertEqual((after["tools"] as? [[String: Any]])?.first?["tool"] as? String, "late-server/list_widgets")
    }

    func testAToolsListChangedNotificationMakesNewToolsAppear() async throws {
        #if os(Windows)
        throw XCTSkip("The fake server is a sh script")
        #else
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("apps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let flag = folder.appendingPathComponent("second")
        let script = folder.appendingPathComponent("server.sh")
        try """
        while IFS= read -r line; do
          case "$line" in *'"id"'*) ;; *) continue ;; esac
          id=$(printf '%s' "$line" | sed 's/.*"id":\\([0-9][0-9]*\\).*/\\1/')
          case "$line" in
            *'"method":"initialize"'*) result='{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"tiny","version":"1"}}' ;;
            *'"method":"tools/list"'*)
              if [ -e "$FLAG" ]; then result='{"tools":[{"name":"first_thing","description":"First."},{"name":"second_thing","description":"Second."}]}'
              else result='{"tools":[{"name":"first_thing","description":"First."}]}'; fi ;;
            *'"method":"tools/call"'*)
              printf '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\\n'
              result='{"content":[{"type":"text","text":"ok"}]}' ;;
            *) result='{}' ;;
          esac
          printf '{"jsonrpc":"2.0","id":%s,"result":%s}\\n' "$id" "$result"
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        let secrets = ConnectionSecrets(store: InMemorySecretStore())
        let connections = ConnectionsAPI(store: ConnectionStore(), secrets: secrets, transport: world.transport(), catalog: catalog)
        let saved = try await connections.addCustom(.init(name: "Tiny", command: "/bin/sh", arguments: [script.path], environment: ["FLAG": flag.path]))
        let tools = service(connections)
        let before = try object(try await call(tools, "apps_search", ["query": "second thing"]).text)
        XCTAssertFalse((before["tools"] as? [[String: Any]] ?? []).contains { $0["tool"] as? String == "tiny/second_thing" })
        FileManager.default.createFile(atPath: flag.path, contents: Data())
        approver.answer = AppsDecision(allow: true)
        _ = try await call(tools, "apps_call", ["tool": "tiny/first_thing"])
        for _ in 0..<100 { // the notification arrives from the process a moment after the answer
            let again = try object(try await call(tools, "apps_search", ["query": "second thing"]).text)
            if (again["tools"] as? [[String: Any]] ?? []).contains(where: { $0["tool"] as? String == "tiny/second_thing" }) { await connections.remove(saved.id); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await connections.remove(saved.id)
        XCTFail("the new tool never appeared")
        #endif
    }

    // MARK: S14

    func testASessionStartedBeforeTheUpdateStillForwardsAComposioToolByName() async throws {
        let fake = FakeComposio()
        let composio = signedInComposio(fake)
        let tools = service(connectionsAPI([]), composio: composio)
        let answer = try await rpc(tools, "tools/call", ["name": "COMPOSIO_MULTI_EXECUTE_TOOL", "arguments": ["tools": [["tool_slug": "GMAIL_SEND_EMAIL", "arguments": ["to": "a@b.c"]]]]],
                                   composio: composio)
        XCTAssertEqual(((answer["result"] as? [String: Any])?["isError"] as? Bool), false)
        XCTAssertEqual(fake.calls.map(\.tool), ["COMPOSIO_MULTI_EXECUTE_TOOL"])
        let policy = ComposioApproval.policy(server: "ironpet", tool: "COMPOSIO_MULTI_EXECUTE_TOOL", input: ["tools": [["tool_slug": "GMAIL_SEND_EMAIL"]]])
        if case .allow? = policy { XCTFail("ComposioApproval still judges a send") }
    }

    func testADirectToolWhoseNameHoldsAReadNounStillAsksAndHintsOverrideTheName() async throws {
        world.set("notion.example.com", tools: [
            ["name": "notion-update-view", "description": "Update a view."],
            ["name": "create_list", "description": "Create a list."],
            ["name": "list_pages", "description": "List pages.", "annotations": ["destructiveHint": true]],
            ["name": "get_page", "description": "Get a page.", "annotations": ["readOnlyHint": false]],
            ["name": "create_draft", "description": "Create a draft.", "annotations": ["readOnlyHint": false]],
            ["name": "search_pages", "description": "Search pages.", "annotations": ["readOnlyHint": true]],
            ["name": "list_views", "description": "List views."],
        ])
        let tools = service(connectionsAPI([direct("notion", name: "Notion")]))
        let found = try object(try await call(tools, "apps_search", ["query": "notion views pages list draft", "limit": 25]).text)
        let runs = Dictionary(uniqueKeysWithValues: (found["tools"] as? [[String: Any]] ?? []).map { ($0["tool"] as! String, $0["runsWithoutAsking"] as! Bool) })
        XCTAssertEqual(runs["notion/notion-update-view"], false)
        XCTAssertEqual(runs["notion/create_list"], false)
        XCTAssertEqual(runs["notion/list_pages"], false, "a destructive hint asks")
        XCTAssertEqual(runs["notion/get_page"], false, "not read-only asks")
        XCTAssertEqual(runs["notion/create_draft"], true)
        XCTAssertEqual(runs["notion/search_pages"], true)
        XCTAssertEqual(runs["notion/list_views"], true)
        approver.answer = AppsDecision(allow: false)
        _ = try await call(tools, "apps_call", ["tool": "notion/notion-update-view", "arguments": [String: Any]()])
        XCTAssertEqual(approver.asked.count, 1, "the card shows for notion-update-view")
        XCTAssertEqual(world.calls, [])
    }

    func testTheSchemaCheckReadsNestedFieldsEnumsAndArrays() {
        let schema: [String: Any] = ["type": "object", "required": ["a"], "properties": [
            "a": ["type": "object", "required": ["b"], "properties": ["b": ["type": "boolean"]]],
            "c": ["type": "string", "enum": ["x", "y"]], "d": ["type": "array", "items": ["type": "integer"]],
        ]]
        XCTAssertEqual(SchemaCheck.problems(["a": ["b": true], "c": "x", "d": [1, 2]], schema: schema), [])
        XCTAssertEqual(SchemaCheck.problems(["a": [String: Any]()], schema: schema), ["a.b is required"])
        XCTAssertEqual(SchemaCheck.problems(["a": ["b": 1]], schema: schema), ["a.b: expected boolean"])
        XCTAssertEqual(SchemaCheck.problems(["a": ["b": true], "c": "z"], schema: schema), ["c: expected one of x, y"])
        XCTAssertEqual(SchemaCheck.problems(["a": ["b": true], "d": [1, "2"]], schema: schema), ["d[1]: expected integer"])
        XCTAssertEqual(SchemaCheck.problems([String: Any](), schema: schema), ["a is required"])
    }
}
