import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// A trick sent to the headless server goes to the desktop apps that show the pet, as a `pet.trick` event. The server has no pet window.
@MainActor
final class HostTrickTests: XCTestCase {
    private var host: HostApp?
    private var token = ""
    private var port = 0

    override func setUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-tricks-\(UUID().uuidString)")
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setEnvironment("IRONPET_ROOT", root.path) }
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Trick host", autoAllowPairing: true))
        try await app.start()
        host = app
        port = try XCTUnwrap(app.server.port)
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "Trick client", kind: .windows,
                                           pollInterval: .milliseconds(50)).run()
        token = paired.token
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    private func send(_ method: String, _ path: String, body: String = "{}") async throws -> (status: Int, json: [String: Any]) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method != "GET" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, json)
    }

    private nonisolated static func trickEvents(_ socket: TestSocket) -> [[String: Any]] {
        socket.texts.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }.filter { $0["kind"] as? String == "pet.trick" }
    }

    func testEveryTrickReachesAnAppThatShowsThePetAndIsListedByName() async throws {
        let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
        defer { socket.drop() }
        _ = await socket.wait { !$0.texts.isEmpty }
        let shown = try await send("POST", "/v1/pet/shown", body: #"{"shown":true}"#)
        XCTAssertEqual(shown.status, 200)
        let listed = try await send("GET", "/v1/pet")
        XCTAssertEqual(listed.json["tricks"] as? [String], PetTrick.allCases.map(\.rawValue))
        for trick in PetTrick.allCases {
            let encoded = trick.rawValue.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trick.rawValue
            let reply = try await send("POST", "/v1/pet/tricks/\(encoded)")
            XCTAssertEqual(reply.status, 200, trick.rawValue)
        }
        let all = await socket.wait { Self.trickEvents($0).count == PetTrick.allCases.count }
        XCTAssertTrue(all, "events: \(Self.trickEvents(socket))")
        XCTAssertEqual(Self.trickEvents(socket).compactMap { $0["id"] as? String }, PetTrick.allCases.map(\.rawValue))
        XCTAssertNil(Self.trickEvents(socket).first?["agentId"], "agent 1's pet has no agent id")
        XCTAssertNotNil(Self.trickEvents(socket).first?["at"], "the app drops an event by its time")
    }

    func testAnUnknownTrickIsStill404() async throws {
        let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
        defer { socket.drop() }
        _ = await socket.wait { !$0.texts.isEmpty }
        _ = try await send("POST", "/v1/pet/shown", body: #"{"shown":true}"#)
        let reply = try await send("POST", "/v1/pet/tricks/Moonwalk")
        XCTAssertEqual(reply.status, 404)
        XCTAssertTrue(((reply.json["error"] as? [String: Any])?["message"] as? String)?.contains("the pet does not know") == true, "\(reply.json)")
        // Nothing shows the pet in this host before the report, and an unknown name is still 404, not 409.
        _ = try await send("POST", "/v1/pet/shown", body: #"{"shown":false}"#)
        let again = try await send("POST", "/v1/pet/tricks/Moonwalk")
        XCTAssertEqual(again.status, 404)
    }

    func testWithNoPetShownTheAnswerIs409AndNothingIsPublished() async throws {
        let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
        defer { socket.drop() }
        _ = await socket.wait { !$0.texts.isEmpty }
        let none = try await send("POST", "/v1/pet/tricks/Wave")
        XCTAssertEqual(none.status, 409)
        XCTAssertEqual((none.json["error"] as? [String: Any])?["code"] as? String, "no_pet_shown")
        _ = try await send("POST", "/v1/pet/shown", body: #"{"shown":true}"#)
        _ = try await send("POST", "/v1/pet/shown", body: #"{"shown":false}"#)
        let hidden = try await send("POST", "/v1/pet/tricks/Wave")
        XCTAssertEqual(hidden.status, 409, "Show pet turned off again")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(Self.trickEvents(socket).isEmpty)
    }

    func testAClosedSocketStopsCounting() async throws {
        let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
        _ = await socket.wait { !$0.texts.isEmpty }
        _ = try await send("POST", "/v1/pet/shown", body: #"{"shown":true}"#)
        let ok = try await send("POST", "/v1/pet/tricks/Wave")
        XCTAssertEqual(ok.status, 200)
        try await socket.close()
        for _ in 0..<100 where host?.api.pet.isShown() == true { try await Task.sleep(nanoseconds: 20_000_000) }
        let after = try await send("POST", "/v1/pet/tricks/Wave")
        XCTAssertEqual(after.status, 409, "the app that closed its socket no longer shows the pet")
    }

    func testATrickIsNotReplayedToAReconnectingApp() async throws {
        let first = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
        defer { first.drop() }
        _ = await first.wait { !$0.texts.isEmpty }
        _ = try await send("POST", "/v1/pet/shown", body: #"{"shown":true}"#)
        _ = try await send("POST", "/v1/pet/tricks/Dance")
        _ = await first.wait { !Self.trickEvents($0).isEmpty }
        let second = try await TestSocket.connect(port: port, path: "/v1/events?since=0&epoch=\(host?.api.events.epoch ?? "")", token: token)
        defer { second.drop() }
        _ = await second.wait { $0.texts.contains { $0.contains("resumed") || $0.contains("resync") } }
        XCTAssertTrue(Self.trickEvents(second).isEmpty, "a replay must not play an old trick: \(second.texts)")
    }
}
