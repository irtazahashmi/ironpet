@testable import IronPetKit
import Combine
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The Agent step's footer. The window disables Continue while the agent model detects, so the window's model has to
/// announce the end of detection or the button stays disabled.
@MainActor
final class OnboardingAgentStepTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-onboarding-agent-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func claude() -> ACPAgent { ACPAgent(id: "claude", name: "Claude Code", command: "claude", args: [], helper: nil) }

    private func model(agent: OnboardingAgentModel) -> OnboardingModel {
        var flow = OnboardingFlow(steps: [.welcome, .agent, .ready])
        flow.next()
        let store = OnboardingStore(file: directory.appendingPathComponent("onboarding.json"))
        let pet = PetStepModel(creation: PetCreation(creator: NeverCreator()) { _ in "" }, entries: [])
        return OnboardingModel(flow: flow, store: store, agent: agent, pet: pet, composio: ComposioAPI(store: .unsupported, transport: { _ in (Data(), 404) }), openSettings: { _ in })
    }

    // MARK: S1, S4

    func testWindowModelAnnouncesTheEndOfDetectionSoContinueRedraws() async {
        let agent = OnboardingAgentModel()
        agent.installed = { [self] in [claude()] }
        let model = model(agent: agent)
        var announced = 0
        let watch = model.objectWillChange.sink { announced += 1 }
        defer { watch.cancel() }

        XCTAssertTrue(agent.isDetecting, "Continue is disabled while detection runs")
        await agent.detect()
        XCTAssertFalse(agent.isDetecting)
        XCTAssertGreaterThan(announced, 0, "the window observes only OnboardingModel, so it must hear detection end")
    }

    // MARK: S2

    func testContinueOnTheBuiltinAgentOpensItsScreen() async {
        let builtin = ACPAgent(id: "builtin", name: "Built-in", command: "", args: [], helper: nil, builtin: true)
        let agent = OnboardingAgentModel()
        agent.installed = { [] }
        await agent.detect()
        agent.selected = builtin
        agent.confirmAgent()
        XCTAssertEqual(agent.screen, .builtin)
    }

    // MARK: S3

    func testContinueOnADetectedAgentOpensItsModelPicker() async {
        let agent = OnboardingAgentModel()
        agent.installed = { [self] in [claude()] }
        agent.fetchModels = { _ in [] }
        await agent.detect()
        agent.selected = claude()
        agent.confirmAgent()
        XCTAssertEqual(agent.screen, .models)
    }
}

/// The pet step is not under test, so its creator never runs.
@MainActor private final class NeverCreator: PetCreator {
    func create(description: String) async throws -> URL { throw CancellationError() }
}
