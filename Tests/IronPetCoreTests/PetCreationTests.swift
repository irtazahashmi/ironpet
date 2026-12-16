@testable import IronPetKit
import XCTest
@testable import IronPetCore

/// A creator the test finishes by hand, so "slow" is deterministic.
@MainActor
private final class SlowCreator: PetCreator {
    private(set) var requests: [String] = []
    private var waiting: CheckedContinuation<URL, Error>?

    func create(description: String) async throws -> URL {
        requests.append(description)
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }

    var isWaiting: Bool { waiting != nil }
    func finish(with url: URL) { waiting?.resume(returning: url); waiting = nil }
    func fail(_ error: Error) { waiting?.resume(throwing: error); waiting = nil }
}

private struct DrawingFailed: LocalizedError {
    var errorDescription: String? { "The agent stopped before it saved a sheet." }
}

@MainActor
final class PetCreationTests: XCTestCase {
    private let sheet = URL(fileURLWithPath: "/tmp/red-fox.png")

    /// Gives the main actor a few turns. Only for asserting that nothing happened, where there is no state to wait for.
    private func settle() async {
        for _ in 0..<5 { await Task.yield() }
    }

    /// Waits until `condition` holds, for up to 10 seconds. Counting yields is not enough on a loaded CI runner, because
    /// the other task may not have been scheduled yet when the yields run out.
    private func wait(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    }

    // MARK: S2 a slow creation does not block, and the new pet takes over when it is ready

    func testStartReturnsAtOnceAndTheCurrentPetStaysUntilTheSheetArrives() async {
        let creator = SlowCreator()
        var applied: [URL] = []
        let creation = PetCreation(creator: creator) { applied.append($0); return "Red fox" }

        creation.start(description: "  a red fox with a scarf ")
        await wait { creator.isWaiting }

        XCTAssertEqual(creation.state, .creating(description: "a red fox with a scarf"))
        XCTAssertEqual(creator.requests, ["a red fox with a scarf"])
        XCTAssertTrue(applied.isEmpty, "the picked or default pet stays while the agent draws")
    }

    func testTheNewPetReplacesTheCurrentOneWhenTheSheetArrives() async {
        let creator = SlowCreator()
        var applied: [URL] = []
        let creation = PetCreation(creator: creator) { applied.append($0); return "Red fox" }
        var seen: [PetCreation.State] = []
        creation.onChange = { seen.append($0) }

        creation.start(description: "a red fox with a scarf")
        await wait { creator.isWaiting }
        creator.finish(with: sheet)
        await wait { if case .ready = creation.state { true } else { false } }

        XCTAssertEqual(applied, [sheet])
        XCTAssertEqual(creation.state, .ready(description: "a red fox with a scarf", name: "Red fox"))
        XCTAssertEqual(seen, [.creating(description: "a red fox with a scarf"),
                              .ready(description: "a red fox with a scarf", name: "Red fox")])
    }

    func testASecondRequestWhileOneIsRunningIsIgnored() async {
        let creator = SlowCreator()
        let creation = PetCreation(creator: creator) { _ in "x" }
        creation.start(description: "a red fox")
        await wait { creator.isWaiting }
        creation.start(description: "a blue whale")
        await settle()
        XCTAssertEqual(creator.requests, ["a red fox"])
    }

    func testABlankDescriptionStartsNothing() async {
        let creator = SlowCreator()
        let creation = PetCreation(creator: creator) { _ in "x" }
        creation.start(description: "  \n ")
        await settle()
        XCTAssertEqual(creation.state, .idle)
        XCTAssertTrue(creator.requests.isEmpty)
    }

    // MARK: S3 a failure tells the user why and keeps the current pet

    func testAFailedCreationReportsTheReasonAndAppliesNothing() async {
        let creator = SlowCreator()
        var applied: [URL] = []
        let creation = PetCreation(creator: creator) { applied.append($0); return "x" }

        creation.start(description: "a red fox")
        await wait { creator.isWaiting }
        creator.fail(DrawingFailed())
        await wait { if case .failed = creation.state { true } else { false } }

        XCTAssertEqual(creation.state, .failed(description: "a red fox", reason: "The agent stopped before it saved a sheet."))
        XCTAssertTrue(applied.isEmpty)
    }

    func testASheetTheAppRefusesIsAFailureAndKeepsTheCurrentPet() async {
        let creator = SlowCreator()
        let creation = PetCreation(creator: creator) { _ in throw DrawingFailed() }
        creation.start(description: "a red fox")
        await wait { creator.isWaiting }
        creator.finish(with: sheet)
        await wait { if case .failed = creation.state { true } else { false } }
        XCTAssertEqual(creation.state, .failed(description: "a red fox", reason: "The agent stopped before it saved a sheet."))
    }

    func testAcknowledgingAFailureLetsTheUserTryAgain() async {
        let creator = SlowCreator()
        let creation = PetCreation(creator: creator) { _ in "x" }
        creation.start(description: "a red fox")
        await wait { creator.isWaiting }
        creator.fail(DrawingFailed())
        await wait { if case .failed = creation.state { true } else { false } }
        creation.acknowledge()
        XCTAssertEqual(creation.state, .idle)

        creation.start(description: "a red fox")
        await wait { creator.requests.count == 2 }
        XCTAssertEqual(creator.requests.count, 2)
    }

    // MARK: cancel

    func testCancelStopsWaitingAndAppliesNothingEvenIfTheCreatorFinishesLater() async {
        let creator = SlowCreator()
        var applied: [URL] = []
        let creation = PetCreation(creator: creator) { applied.append($0); return "x" }
        creation.start(description: "a red fox")
        await wait { creator.isWaiting }
        creation.cancel()
        creator.finish(with: sheet)
        await settle()
        XCTAssertEqual(creation.state, .idle)
        XCTAssertTrue(applied.isEmpty)
    }
}

final class PetStepFlowTests: XCTestCase {
    func testThePetStepIsImplementedBetweenWelcomeAndReady() {
        XCTAssertTrue(OnboardingStep.implemented.contains(.pet))
        XCTAssertEqual(OnboardingStep.implemented.last, .ready)
        XCTAssertEqual(OnboardingStep.pet.indicator, "Pet · 7 of 9")
    }

    func testALateAnswerUpdatesTheSummaryAfterTheUserMovedOn() {
        var flow = OnboardingFlow(steps: [.welcome, .pet, .ready])
        flow.next()                                   // pet
        flow.answer("Drawing “a red fox” (Mochi until it is ready)")
        flow.next()                                   // ready
        flow.answer("Red fox", for: .pet)
        XCTAssertEqual(flow.current, .ready)
        XCTAssertEqual(flow.summary.first?.detail, "Red fox")
    }
}
