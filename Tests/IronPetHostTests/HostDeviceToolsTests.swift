import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The host's tool channel with a desktop client: the client pairs as kind `windows` with no node id, opens `GET /v1/phone-tools` on a
/// real listener, and the host's agents list and call its tools through the host's MCP endpoint.
@MainActor
final class HostDeviceToolsTests: XCTestCase {
    private var host: HostApp?
    private var answering: Task<Void, Never>?

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-tools-\(UUID().uuidString)").path)
        }
    }

    override func tearDown() async throws {
        answering?.cancel()
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    private func startHost() async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Tool host", autoAllowPairing: true))
        try await app.start()
        host = app
        return app
    }

    /// Every test pairs in the same data folder, so each client gets a name no other test used. Two clients with one name would get suffixed prefixes.
    private func uniqueName() -> String { "Rig \(UUID().uuidString.prefix(8).lowercased())" }

    private func pair(_ app: HostApp, name: String? = nil) async throws -> PairedDevice {
        let link = try XCTUnwrap(app.pairingLink())
        return try await PairingFlow(link: link, deviceName: name ?? uniqueName(), nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
    }

    private func open(_ app: HostApp, _ paired: PairedDevice) async throws -> TestSocket {
        let socket = try await TestSocket.connect(port: try XCTUnwrap(app.server.port), path: "/v1/phone-tools", token: paired.token)
        for _ in 0..<200 where !app.server.toolChannels.isReachable(deviceID: paired.deviceID) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(app.server.toolChannels.isReachable(deviceID: paired.deviceID))
        return socket
    }

    /// Answers the host's list and call frames like a desktop client with one tool, `shell_run`. `reply` makes the text of a call result.
    private func serve(_ socket: TestSocket, reply: @escaping @Sendable (_ call: [String: Any]) -> String = { _ in "ran it" }) {
        answering = Task {
            var seen = 0
            while !Task.isCancelled {
                let texts = socket.texts
                for text in texts.dropFirst(seen) {
                    guard let frame = PhoneToolWire.decode(text), let id = frame["id"] as? String else { continue }
                    switch frame["kind"] as? String {
                    case PhoneToolWire.list:
                        let tool: [String: Any] = ["name": "shell_run", "description": "Runs a command.", "inputSchema": ["type": "object", "properties": [String: Any]()]]
                        try? await socket.send(text: PhoneToolWire.encode(["kind": PhoneToolWire.listResult, "id": id, "tools": [tool]]))
                    case PhoneToolWire.call:
                        let result: [String: Any] = ["content": [["type": "text", "text": reply(frame)]], "isError": false]
                        try? await socket.send(fragmentedText: PhoneToolWire.encode(["kind": PhoneToolWire.callResult, "id": id, "result": result]))
                    default: break
                    }
                }
                seen = texts.count
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }

    /// What `ironpet mcp` does: one JSON-RPC message to the agent listener with the local token.
    private func post(_ message: [String: Any]) async throws -> [String: Any] {
        let port = try XCTUnwrap(Int(try String(contentsOf: Paths.portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let token = try String(contentsOf: Paths.tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/mcp")))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        request.setValue(token, forHTTPHeaderField: "x-ironpet-token")
        request.setValue("1", forHTTPHeaderField: MCPEndpoint.agentHeader)
        let (data, _) = try await URLSession.shared.data(for: request)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    // MARK: S1

    func testTheHostsAgentListsAndCallsAClientsToolThroughTheMCPEndpoint() async throws {
        let app = try await startHost()
        let name = uniqueName()
        let prefix = DeviceTools.prefixBase(for: name)
        let paired = try await pair(app, name: name)
        XCTAssertNil(app.service.devices.first { $0.id == paired.deviceID }?.nodeID, "a desktop client with no node id")
        let socket = try await open(app, paired)
        serve(socket)

        let list = try await post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = ((list["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let tool = try XCTUnwrap(tools.first { $0["name"] as? String == "\(prefix)__shell_run" }, "tools: \(tools.compactMap { $0["name"] })")
        XCTAssertTrue((tool["description"] as? String)?.hasPrefix("Runs on \(name). ") == true)

        let call = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                   "params": ["name": "\(prefix)__shell_run", "arguments": ["command": "echo hi"]]])
        let result = try XCTUnwrap(call["result"] as? [String: Any], "\(call)")
        XCTAssertEqual(((result["content"] as? [[String: Any]])?.first?["text"]) as? String, "ran it")
        XCTAssertEqual(result["isError"] as? Bool, false)
        let frames = socket.texts.compactMap(PhoneToolWire.decode).filter { $0["kind"] as? String == PhoneToolWire.call }
        XCTAssertEqual(frames.count, 1)
        let frame = try XCTUnwrap(frames.first)
        XCTAssertEqual(frame["name"] as? String, "shell_run")
        XCTAssertEqual((frame["arguments"] as? [String: Any])?["command"] as? String, "echo hi")
        XCTAssertFalse((frame["agent"] as? String ?? "").isEmpty)
        XCTAssertEqual(frame["server"] as? String, "Tool host")
    }

    // MARK: S5

    func testAnAnswerOf900KiBInSixteenKiBFragmentsIsAccepted() async throws {
        let app = try await startHost()
        let paired = try await pair(app)
        let socket = try await open(app, paired)
        let big = String(repeating: "a", count: 900 << 10)
        serve(socket) { _ in big }
        let answer = try await app.server.toolChannels.call(deviceID: paired.deviceID, name: "shell_run")
        XCTAssertEqual(answer.result.text.utf8.count, 900 << 10)
        XCTAssertNil(socket.closeCode, "the socket stays open")
        XCTAssertEqual(answer.run.ranNode, paired.deviceID)
    }

    func testAMessageOverOneMiBClosesTheSocketWith1009AndFailsTheWaitingCallAsUnknown() async throws {
        let app = try await startHost()
        let paired = try await pair(app)
        let socket = try await open(app, paired)
        let channels = app.server.toolChannels
        let waiting = Task { @MainActor in try await channels.call(deviceID: paired.deviceID, name: "shell_run") }
        for _ in 0..<200 where socket.texts.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let id = try XCTUnwrap(socket.texts.compactMap(PhoneToolWire.decode).first?["id"] as? String)
        let huge = PhoneToolWire.encode(["kind": PhoneToolWire.callResult, "id": id, "result": ["content": [["type": "text", "text": String(repeating: "b", count: (1 << 20) + 100)]], "isError": false]])
        try await socket.send(fragmentedText: huge)
        let closed = await socket.wait { $0.closeCode != nil }
        XCTAssertTrue(closed)
        XCTAssertEqual(socket.closeCode, 1009)
        do { _ = try await waiting.value; XCTFail("expected result_unknown") } catch let failure as RemoteFailure { XCTAssertEqual(failure.code, "result_unknown") }
        for _ in 0..<200 where channels.isReachable(deviceID: paired.deviceID) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(channels.isReachable(deviceID: paired.deviceID))
    }

    // MARK: S10

    func testASecondChannelClosesTheFirstWith4001AndTheAccessLogRecordsIt() async throws {
        let app = try await startHost()
        let paired = try await pair(app)
        let first = try await open(app, paired)
        let channels = app.server.toolChannels
        let waiting = Task { @MainActor in try await channels.call(deviceID: paired.deviceID, name: "shell_run") }
        for _ in 0..<200 where first.texts.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let second = try await TestSocket.connect(port: try XCTUnwrap(app.server.port), path: "/v1/phone-tools", token: paired.token)
        let closed = await first.wait { $0.closeCode != nil }
        XCTAssertTrue(closed)
        XCTAssertEqual(first.closeCode, 4001)
        do { _ = try await waiting.value; XCTFail("expected result_unknown") } catch let failure as RemoteFailure { XCTAssertEqual(failure.code, "result_unknown") }
        XCTAssertTrue(channels.isReachable(deviceID: paired.deviceID), "the second channel is the open one")
        let rows = app.service.store.accessLog(limit: 50).filter { $0.deviceID == paired.deviceID && $0.route == "/v1/phone-tools" }
        XCTAssertTrue(rows.contains { $0.status == 409 }, "the takeover has a row: \(rows)")
        XCTAssertNil(second.closeCode)
    }

    // MARK: Who may open it, and revoking

    func testARevokedDevicesChannelClosesAtOnceAndItsWaitingCallFailsAsUnknown() async throws {
        let app = try await startHost()
        let paired = try await pair(app)
        let socket = try await open(app, paired)
        let channels = app.server.toolChannels
        let waiting = Task { @MainActor in try await channels.call(deviceID: paired.deviceID, name: "shell_run") }
        for _ in 0..<200 where socket.texts.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(app.service.revoke(paired.deviceID))
        do { _ = try await waiting.value; XCTFail("expected result_unknown") } catch let failure as RemoteFailure { XCTAssertEqual(failure.code, "result_unknown") }
        XCTAssertFalse(channels.isReachable(deviceID: paired.deviceID))
        let closed = await socket.wait { $0.isClosed }
        XCTAssertTrue(closed)
    }

    func testAnUnpairedClientCannotOpenTheChannel() async throws {
        let app = try await startHost()
        do {
            _ = try await TestSocket.connect(port: try XCTUnwrap(app.server.port), path: "/v1/phone-tools", token: "ipt_nope")
            XCTFail("expected a refusal")
        } catch {}
        XCTAssertTrue(app.server.toolChannels.reachable.isEmpty)
    }
}
