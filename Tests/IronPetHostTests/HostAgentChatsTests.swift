import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The host serves a chat for every enabled agent, as the Mac app does. The desktop app lists a second pet only when
/// `GET /v1/chat/current?agentId=<id>` answers for it.
@MainActor
final class HostAgentChatsTests: XCTestCase {
    private var host: HostApp?

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-chats-\(UUID().uuidString)").path)
        }
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    /// Lets the supervisor's main-actor turn run after a registry change.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    func testASecondEnabledAgentGetsAChatAndADisabledOneLosesIt() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Chats host"), composioTransport: { _ in (Data(), 404) })
        host = app
        let second = try app.registry.create(name: "Bunny", agentCli: "claude")
        await settle()
        XCTAssertNoThrow(try app.api.chat(for: second.id), "the enabled second agent has a chat after the supervisor reconciled")
        XCTAssertTrue(app.api.chats.runningAgents.contains(second.id))
        _ = try app.registry.update(second.id, AgentRecordPatch(enabled: false))
        await settle()
        XCTAssertThrowsError(try app.api.chat(for: second.id), "a disabled agent has no chat")
    }

    /// The host lists the Mac's 11 tricks in the Mac's order. A press is accepted while a desktop app shows the pet, and an unknown
    /// name is refused with a 404.
    func testTheHostListsTheElevenTricksAndRunsEachWhileAClientShowsThePet() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Tricks host"), composioTransport: { _ in (Data(), 404) })
        host = app
        let names = ["Wave", "Jump", "Dance", "Zoomies", "Stretch", "Drink water", "Write some code", "Look curious", "Sulk", "Take a nap", "Say something"]
        XCTAssertEqual(app.api.pet.tricks(), names)
        app.api.pet.setShown(device: "d1", agents: [AgentOwner.defaultID], shown: true)
        for name in names { XCTAssertNoThrow(try app.api.pet.perform(PerformTrickRequest(name: name)), name) }
        XCTAssertThrowsError(try app.api.pet.perform(PerformTrickRequest(name: "Moonwalk"))) { error in
            XCTAssertEqual((error as? APIError)?.code, .notFound, "\(error)")
        }
    }
}
