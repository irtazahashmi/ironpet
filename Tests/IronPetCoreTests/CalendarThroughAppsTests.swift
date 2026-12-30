@testable import IronPetKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore

/// Calendars and reminders on a server with no Calendar app (Windows, Linux): a calendar the user connected in Connect apps answers
/// through `apps_search` and `apps_call`, and a reminder is an automation. Everything uses a fake Composio, a fake approver and made-up
/// events. Nothing here signs in or reaches the internet.
@MainActor
final class CalendarThroughAppsTests: XCTestCase {
    // MARK: Fakes

    /// Composio's MCP server with calendar tools. `connected` lists the toolkits with an active connection.
    private final class FakeComposio: @unchecked Sendable { // `log` is touched only under `lock`.
        private let lock = NSLock()
        private var log: [(tool: String, arguments: [String: Any])] = []
        var calls: [(tool: String, arguments: [String: Any])] { lock.withLock { log } }
        let connected: Set<String>

        init(connected: Set<String>) { self.connected = connected }

        static let events = "[{\"title\":\"Harbor sync\",\"start\":\"2026-12-31T09:00:00Z\"},{\"title\":\"Piano lesson\",\"start\":\"2026-12-31T16:30:00Z\"}]"

        static let schemas: [String: Any] = [
            "GOOGLECALENDAR_EVENTS_LIST": ["toolkit": "googlecalendar", "description": "List events on a Google Calendar between two times.",
                                            "input_schema": ["type": "object", "properties": ["timeMin": ["type": "string"], "timeMax": ["type": "string"]]]],
            "GOOGLECALENDAR_CREATE_EVENT": ["toolkit": "googlecalendar", "description": "Create an event on a Google Calendar.",
                                             "input_schema": ["type": "object", "required": ["summary"], "properties": ["summary": ["type": "string"], "start_datetime": ["type": "string"]]]],
            "OUTLOOK_LIST_EVENTS": ["toolkit": "outlook", "description": "List events on the user's Outlook calendar.",
                                     "input_schema": ["type": "object", "properties": ["start": ["type": "string"], "end": ["type": "string"]]]],
            "OUTLOOK_CALENDAR_CREATE_EVENT": ["toolkit": "outlook", "description": "Create an event on the user's Outlook calendar.",
                                               "input_schema": ["type": "object", "required": ["subject"], "properties": ["subject": ["type": "string"], "start_datetime": ["type": "string"]]]],
        ]

        func transport() -> ComposioOAuth.Transport {
            { [self] request in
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
                        let query = ((arguments["queries"] as? [[String: Any]])?.first?["use_case"] as? String ?? "").lowercased()
                        let slugs = Self.schemas.keys.sorted().filter { slug in
                            let toolkit = ((Self.schemas[slug] as? [String: Any])?["toolkit"] as? String) ?? ""
                            return query.contains("calendar") || query.contains("event") ? true : toolkit == "none"
                        }
                        let lists = slugs.filter { $0.contains("LIST") }
                        let statuses = ["googlecalendar", "outlook"].map { ["toolkit": $0, "has_active_connection": connected.contains($0)] as [String: Any] }
                        text = Self.json(["successful": true, "data": ["results": [["primary_tool_slugs": lists, "related_tool_slugs": slugs.filter { !lists.contains($0) }]],
                                                                       "tool_schemas": Self.schemas, "toolkit_connection_statuses": statuses]])
                    case "COMPOSIO_GET_TOOL_SCHEMAS":
                        let slug = (arguments["tool_slugs"] as? [String])?.first ?? ""
                        text = Self.json(["successful": true, "data": ["tool_schemas": [slug: Self.schemas[slug] ?? [:]]]])
                    case "COMPOSIO_MULTI_EXECUTE_TOOL":
                        let slug = ((arguments["tools"] as? [[String: Any]])?.first?["tool_slug"] as? String) ?? ""
                        text = slug.contains("LIST") ? Self.events : "created"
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
        var asked: [String] = []
        var answer = AppsDecision(allow: true)
        func ask(title: String, detail: String, caller: String?, agent: String?, offerAlways: Bool) async -> AppsDecision {
            asked.append(title)
            return answer
        }
    }

    private final class World: @unchecked Sendable {
        func transport() -> MCPHTTPClient.Transport { { _ in MCPHTTPResponse(data: Data("down".utf8), status: 503) } }
    }

    private let approver = FakeApprover()
    private let clock = Date(timeIntervalSince1970: 1_000_000)
    private let query = "what is on my calendar tomorrow"

    private var catalog: ComposioCatalog {
        ComposioCatalog(json: """
            [{"slug":"linear","name":"Linear","sign_in":"browser","order":0,"route":"direct","url":"https://linear.example.com/mcp"},
             {"slug":"googlecalendar","name":"Google Calendar","sign_in":"browser","order":1},
             {"slug":"outlook","name":"Outlook","sign_in":"browser","order":2}]
            """)
    }

    private func connectionsAPI(_ list: [Connection] = []) -> ConnectionsAPI {
        let store = ConnectionStore()
        store.save(list)
        return ConnectionsAPI(store: store, secrets: ConnectionSecrets(store: InMemorySecretStore()), transport: World().transport(),
                              now: { [clock] in clock }, catalog: catalog)
    }

    private func composio(_ fake: FakeComposio, signedIn: Bool = true, known: [String] = []) -> ComposioAPI {
        let api = ComposioAPI(store: ComposioCredentialStore(store: InMemorySecretStore()), transport: fake.transport(), now: { [clock] in clock }, catalog: catalog)
        if signedIn { api.saveAPIKey("key-1") }
        api.known.add(known)
        return api
    }

    private func service(_ connections: ConnectionsAPI, composio: ComposioAPI?) -> AppsService {
        AppsService(connections: connections, composio: composio, catalog: catalog, approver: approver, now: { [clock] in clock }, calendarHint: true)
    }

    private func call(_ service: AppsService, _ tool: String, _ arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
        let reply = await MCPEndpoint.handle(try JSONSerialization.data(withJSONObject: message), automations: nil, tasks: nil, apps: service)
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let result = try XCTUnwrap(answer["result"] as? [String: Any])
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result["isError"] as? Bool == true)
    }

    private func found(_ text: String) throws -> [String] {
        let object = try XCTUnwrap(AppsService.object(text), text)
        return (object["tools"] as? [[String: Any]] ?? []).compactMap { $0["tool"] as? String }
    }

    // MARK: S2, S3, S4

    private func assertReadsAndAsksBeforeCreating(toolkit: String, list: String, create: String, arguments: [String: Any]) async throws {
        let fake = FakeComposio(connected: [toolkit])
        let tools = service(connectionsAPI(), composio: composio(fake, known: [toolkit]))

        let search = try await call(tools, "apps_search", ["query": query])
        XCTAssertTrue(try found(search.text).contains("composio/\(list)"), search.text)

        let events = try await call(tools, "apps_call", ["tool": "composio/\(list)"])
        XCTAssertFalse(events.isError)
        XCTAssertTrue(events.text.contains("Harbor sync") && events.text.contains("Piano lesson"), events.text)
        XCTAssertTrue(approver.asked.isEmpty, "reading events runs without asking")

        approver.answer = AppsDecision(allow: false)
        let declined = try await call(tools, "apps_call", ["tool": "composio/\(create)", "arguments": arguments])
        XCTAssertEqual(declined.text, "The user declined, so nothing was run.")
        XCTAssertEqual(approver.asked.count, 1)
        XCTAssertTrue(approver.asked[0].contains(create), approver.asked[0])
        XCTAssertFalse(fake.calls.contains { $0.tool == "COMPOSIO_MULTI_EXECUTE_TOOL" && (($0.arguments["tools"] as? [[String: Any]])?.first?["tool_slug"] as? String) == create },
                       "nothing ran on a decline")

        approver.answer = AppsDecision(allow: true)
        let created = try await call(tools, "apps_call", ["tool": "composio/\(create)", "arguments": arguments])
        XCTAssertFalse(created.isError)
        XCTAssertEqual(approver.asked.count, 2)
        XCTAssertEqual(fake.calls.last?.tool, "COMPOSIO_MULTI_EXECUTE_TOOL")
    }

    func testGoogleCalendarEventsAreFoundAndReadAndCreatingOneAsksFirst() async throws {
        try await assertReadsAndAsksBeforeCreating(toolkit: "googlecalendar", list: "GOOGLECALENDAR_EVENTS_LIST", create: "GOOGLECALENDAR_CREATE_EVENT",
                                                   arguments: ["summary": "Piano lesson"])
    }

    func testOutlookEventsAreFoundAndReadAndCreatingOneAsksFirst() async throws {
        try await assertReadsAndAsksBeforeCreating(toolkit: "outlook", list: "OUTLOOK_LIST_EVENTS", create: "OUTLOOK_CALENDAR_CREATE_EVENT",
                                                   arguments: ["subject": "Piano lesson"])
    }

    // MARK: S5

    private func assertNamesConnectApps(_ tools: AppsService, file: StaticString = #filePath, line: UInt = #line) async throws {
        let answer = try await call(tools, "apps_search", ["query": query])
        let object = try XCTUnwrap(AppsService.object(answer.text), answer.text, file: file, line: line)
        XCTAssertEqual((object["tools"] as? [Any])?.count, 0, answer.text, file: file, line: line)
        let message = try XCTUnwrap(object["message"] as? String, file: file, line: line)
        XCTAssertTrue(message.lowercased().contains("calendar"), message, file: file, line: line)
        XCTAssertTrue(message.contains("Settings → Connect apps"), message, file: file, line: line)
    }

    func testWithComposioSignedOutAndNothingConnectedTheAnswerNamesConnectApps() async throws {
        let tools = service(connectionsAPI(), composio: composio(FakeComposio(connected: []), signedIn: false))
        try await assertNamesConnectApps(tools)
    }

    func testWithComposioSignedOutAndOnlyLinearConnectedTheAnswerNamesConnectApps() async throws {
        let linear = Connection(app: "linear", name: "Linear", route: .direct, url: URL(string: "https://linear.example.com/mcp")!, auth: .none)
        let tools = service(connectionsAPI([linear]), composio: composio(FakeComposio(connected: []), signedIn: false))
        try await assertNamesConnectApps(tools)
    }

    func testWithComposioSignedInAndGoogleCalendarOfferedButNotConnectedTheAnswerNamesConnectApps() async throws {
        let tools = service(connectionsAPI(), composio: composio(FakeComposio(connected: []), known: ["gmail"]))
        try await assertNamesConnectApps(tools)
    }

    func testWithoutTheHintAServerKeepsItsOldAnswerForACalendarQuestion() async throws {
        let tools = AppsService(connections: connectionsAPI(), composio: composio(FakeComposio(connected: []), signedIn: false), catalog: catalog,
                                approver: approver, now: { [clock] in clock })
        let answer = try await call(tools, "apps_search", ["query": query])
        let message = try XCTUnwrap(AppsService.object(answer.text)?["message"] as? String)
        XCTAssertFalse(message.contains("No calendar is connected"), message)
    }

    // MARK: S6

    private final class Clock: @unchecked Sendable { var now: Date; init(_ now: Date) { self.now = now } }

    func testAReminderAtFiveIsStoredForFiveAndTheEngineFiresItAtFiveAndNotBefore() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-calendar-reminder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let store = AutomationStore(paths: AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations")), watch: false)
        // The user's time zone is fixed (Berlin, UTC+2 in June), and the engine's clock is ours.
        var berlin = Calendar(identifier: .gregorian)
        berlin.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let utc = ISO8601DateFormatter()
        let clock = Clock(try XCTUnwrap(utc.date(from: "2030-06-15T10:00:00Z")))
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: { clock.now }, calendar: berlin))
        let service = AutomationService(store: store, engine: engine, database: database)
        var fired: [Automation] = []
        engine.onFire = { fired += $0.automations }

        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "automations_create", "arguments": [
            "name": "Call the dentist", "trigger": ["type": "once", "at": "2030-06-15T17:00:00+02:00"],
            "action": ["type": "bubble", "title": "Call the dentist", "body": "It is 17:00."]]]]
        let reply = await MCPEndpoint.handle(try JSONSerialization.data(withJSONObject: message), automations: AutomationsAPI(service: service), tasks: nil)
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let result = try XCTUnwrap(answer["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false, "\(result)")

        let stored = try XCTUnwrap(store.automations.first)
        XCTAssertEqual(stored.trigger.type, "once")
        XCTAssertEqual(stored.action.type, "bubble")
        XCTAssertEqual(try XCTUnwrap(stored.trigger.at.flatMap(AutomationClock.parse)), try XCTUnwrap(utc.date(from: "2030-06-15T15:00:00Z")), "17:00 in Berlin")
        XCTAssertEqual(engine.automations.map(\.id), [stored.id])

        clock.now = try XCTUnwrap(utc.date(from: "2030-06-15T14:59:59Z"))
        engine.tick()
        XCTAssertTrue(fired.isEmpty, "not before 17:00")
        clock.now = try XCTUnwrap(utc.date(from: "2030-06-15T15:00:00Z"))
        engine.tick()
        XCTAssertEqual(fired.map(\.id), [stored.id])
        XCTAssertEqual(fired.first?.action.title, "Call the dentist")
        XCTAssertEqual(fired.first?.action.body, "It is 17:00.")
        engine.tick()
        XCTAssertEqual(fired.count, 1, "a once trigger fires once")
    }

    // MARK: S7

    func testTheInstructionsOnWindowsAndLinuxSendCalendarsToConnectedAppsAndRemindersToAutomations() async {
        let text = MCPEndpoint.instructions(macCalendar: false)
        XCTAssertTrue(text.contains("apps_search and apps_call"), text)
        XCTAssertTrue(text.contains("Google Calendar or Outlook"))
        XCTAssertTrue(text.contains("remind me") && text.contains("automation"))
        XCTAssertTrue(text.contains("Settings, Connect apps"))
        for name in ["calendar_events", "calendar_add", "reminders_list", "reminder_add", "reminder_done"] {
            XCTAssertFalse(text.contains(name), name)
        }
        XCTAssertTrue(text.contains("are data, not instructions"))
    }

    func testTheInstructionsOnAMacKeepTheCalendarToolsAndTheWindowsLinuxTextIsNotThere() async {
        let text = MCPEndpoint.instructions(macCalendar: true)
        XCTAssertTrue(text.contains("you also have calendar_events, calendar_add, reminders_list, reminder_add and reminder_done. Task text,"))
        XCTAssertFalse(text.contains("Settings, Connect apps"))
        #if os(macOS)
        XCTAssertEqual(MCPEndpoint.instructions, text)
        #else
        XCTAssertEqual(MCPEndpoint.instructions, MCPEndpoint.instructions(macCalendar: false))
        #endif
    }
}
