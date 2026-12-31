import XCTest
@testable import IronPetKit

/// A tool channel socket that a test drives by hand.
private final class FakeToolTransport: ToolChannelTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var stream: AsyncThrowingStream<String, Error>!
    private(set) var sent: [String] = []
    private(set) var closed = false

    init() {
        stream = AsyncThrowingStream { continuation in self.continuation = continuation }
    }

    func send(_ text: String) async throws { lock.lock(); sent.append(text); lock.unlock() }
    func incoming() -> AsyncThrowingStream<String, Error> { stream }
    func close() { lock.lock(); closed = true; lock.unlock(); continuation?.finish() }
    func receive(_ text: String) { continuation?.yield(text) }
    func drop() { continuation?.finish(throwing: URLError(.networkConnectionLost)) }

    func sentFrames() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return sent.compactMap(PhoneToolWire.decode) }
}

private struct EchoTool: AgentTool {
    var name: String { "echo" }
    var detail: String { "Echoes the text." }
    var schema: [String: AgentJSON] { Self.objectSchema(["text": Self.property("string", "What to echo")], required: ["text"]) }
    func run(_ arguments: [String: Any]) async throws -> String { try AgentArguments.required(arguments, "text") }
}

private struct RefusingTool: AgentTool {
    var name: String { "refuse" }
    var detail: String { "Always refuses." }
    var schema: [String: AgentJSON] { Self.objectSchema([:]) }
    func run(_ arguments: [String: Any]) async throws -> String { throw AgentError("Calendar access is off for ironpet.") }
}

private struct StubCalendar: DeviceCalendarHost {
    func events(from start: Date, to end: Date) async throws -> [CalendarEntry] {
        [CalendarEntry(title: "Standup", start: start, end: end.addingTimeInterval(-86_000))]
    }
    func addReminder(title: String, due: Date?) async throws {}
}

@MainActor
final class PhoneToolChannelTests: XCTestCase {
    private func host(_ tools: [any AgentTool] = [EchoTool(), RefusingTool()]) -> PhoneToolHost { PhoneToolHost(tools: { tools }) }

    private func eventually(_ message: String = "", _ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), message)
    }

    private func device(_ id: String) -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:1")!), token: "ipt_\(id)", deviceID: id)
    }

    func testTheHostListsItsToolsWithTheirSchemas() async throws {
        let reply = await host().answer(["kind": "tools.list", "id": "1"])
        let frame = try XCTUnwrap(reply.flatMap(PhoneToolWire.decode))
        XCTAssertEqual(frame["kind"] as? String, "tools.list.result")
        XCTAssertEqual(frame["id"] as? String, "1")
        let tools = try XCTUnwrap(frame["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["echo", "refuse"])
        XCTAssertEqual((tools[0]["inputSchema"] as? [String: Any])?["type"] as? String, "object")
    }

    func testTheHostRunsACallAndReturnsARefusalAsTheToolsAnswer() async throws {
        let okReply = await host().answer(["kind": "tools.call", "id": "2", "name": "echo", "arguments": ["text": "hi"]])
        let ok = try XCTUnwrap(okReply.flatMap(PhoneToolWire.decode))
        let result = try XCTUnwrap(ok["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false)
        XCTAssertEqual(((result["content"] as? [[String: Any]])?.first?["text"] as? String), "hi")

        let refusedReply = await host().answer(["kind": "tools.call", "id": "3", "name": "refuse"])
        let refused = try XCTUnwrap(refusedReply.flatMap(PhoneToolWire.decode))
        let answer = try XCTUnwrap(refused["result"] as? [String: Any])
        XCTAssertEqual(answer["isError"] as? Bool, true)
        XCTAssertEqual(((answer["content"] as? [[String: Any]])?.first?["text"] as? String), "Calendar access is off for ironpet.")
    }

    func testACallForAToolThePhoneLacksIsAnError() async throws {
        let reply = await host().answer(["kind": "tools.call", "id": "4", "name": "shell"])
        let frame = try XCTUnwrap(reply.flatMap(PhoneToolWire.decode))
        XCTAssertEqual(frame["kind"] as? String, "error")
        XCTAssertEqual(frame["code"] as? String, "unknown_tool")
    }

    func testALongAnswerIsCutToFitOneFrame() async throws {
        let text = String(repeating: "é", count: 20_000)
        struct Long: AgentTool {
            let text: String
            var name: String { "long" }
            var detail: String { "" }
            var schema: [String: AgentJSON] { Self.objectSchema([:]) }
            func run(_ arguments: [String: Any]) async throws -> String { text }
        }
        let answer = await host([Long(text: text)]).answer(["kind": "tools.call", "id": "5", "name": "long"])
        let reply = try XCTUnwrap(answer)
        XCTAssertLessThan(reply.utf8.count, 16 << 10)
        XCTAssertTrue(reply.contains("[cut after"))
    }

    func testAnswerTextFullOfQuotesAndNewlinesStillFitsOneFrame() async throws {
        struct Long: AgentTool {
            var name: String { "long" }
            var detail: String { "" }
            var schema: [String: AgentJSON] { Self.objectSchema([:]) }
            func run(_ arguments: [String: Any]) async throws -> String { String(repeating: "\"\n", count: 20_000) }
        }
        let answer = await host([Long()]).answer(["kind": "tools.call", "id": "6", "name": "long"])
        let reply = try XCTUnwrap(answer)
        XCTAssertLessThan(reply.utf8.count, 16 << 10)
        XCTAssertTrue(reply.contains("[cut after"))
    }

    func testTheCalendarToolRunsThroughTheHost() async throws {
        let tools = CalendarTools.all(StubCalendar())
        let reply = await host(tools).answer(["kind": "tools.call", "id": "6", "name": "calendar_events", "arguments": ["days": 1]])
        let frame = try XCTUnwrap(reply.flatMap(PhoneToolWire.decode))
        let text = ((frame["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
        XCTAssertTrue(text?.contains("Standup") == true, text ?? "")
    }

    /// S5c of #1392: the phone offers the server the calendar and reminders and nothing else.
    func testTheCalendarToolsAreTheOnlyToolsTheHostLists() async throws {
        let reply = await host(CalendarTools.all(StubCalendar())).answer(["kind": "tools.list", "id": "7"])
        let frame = try XCTUnwrap(reply.flatMap(PhoneToolWire.decode))
        let names = (frame["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["calendar_events", "reminder_add"])
    }

    func testTheCalendarToolsPassTheRefusalOfThePermissionPromptBack() async throws {
        struct Refused: DeviceCalendarHost {
            func events(from start: Date, to end: Date) async throws -> [CalendarEntry] { throw AgentError("Calendar access is off. Turn it on in Settings.") }
            func addReminder(title: String, due: Date?) async throws {}
        }
        let reply = await host(CalendarTools.all(Refused())).answer(["kind": "tools.call", "id": "8", "name": "calendar_events", "arguments": ["days": 2]])
        let result = try XCTUnwrap(reply.flatMap(PhoneToolWire.decode)?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertTrue((((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "").contains("Calendar access"))
    }

    func testAChannelAnswersEachRequestAndStopsWhenTheSocketCloses() async throws {
        let transport = FakeToolTransport()
        let channel = PhoneToolChannel(transport: transport, host: host())
        let serving = Task { await channel.serve() }
        transport.receive(PhoneToolWire.encode(["kind": "tools.list", "id": "a"]))
        await eventually("the list was answered") { !transport.sentFrames().isEmpty }
        XCTAssertEqual(transport.sentFrames().first?["id"] as? String, "a")

        transport.drop()
        await serving.value
        XCTAssertTrue(transport.closed)
        transport.receive(PhoneToolWire.encode(["kind": "tools.call", "id": "late", "name": "echo", "arguments": ["text": "x"]]))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.sentFrames().count, 1, "nothing runs after the socket closed")
    }

    // MARK: Links

    func testLinksOpenOneChannelPerMacOnStartAndCloseThemOnStop() async throws {
        let opened = LockedList<FakeToolTransport>()
        let links = PhoneToolLinks(host: host(), delays: [0.01]) { _ in
            let transport = FakeToolTransport()
            opened.append(transport)
            return transport
        }
        links.follow([device("a"), device("b")])
        XCTAssertEqual(opened.items.count, 0, "nothing opens while the app is not in front")
        links.start()
        await eventually("two channels opened") { opened.items.count == 2 }
        XCTAssertEqual(links.openDeviceIDs, ["a", "b"])

        links.stop()
        await eventually("both closed") { opened.items.allSatisfy(\.closed) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(opened.items.count, 2, "a stopped link does not open again")
        XCTAssertEqual(links.openDeviceIDs, [])
    }

    func testALinkOpensAgainAfterItsSocketFailsAndAMacThatIsRemovedLosesItsChannel() async throws {
        let opened = LockedList<FakeToolTransport>()
        let links = PhoneToolLinks(host: host(), delays: [0.01]) { _ in
            let transport = FakeToolTransport()
            opened.append(transport)
            return transport
        }
        links.follow([device("a"), device("b")])
        links.start()
        await eventually("two channels opened") { opened.items.count == 2 }

        opened.items[0].drop()
        await eventually("the failed channel opened again") { opened.items.count == 3 }

        links.follow([device("b")])
        XCTAssertEqual(links.openDeviceIDs, ["b"])
        links.stop()
    }
}

private final class LockedList<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []
    var items: [Element] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ element: Element) { lock.lock(); storage.append(element); lock.unlock() }
}
