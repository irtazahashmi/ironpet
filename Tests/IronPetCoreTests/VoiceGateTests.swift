import XCTest
@testable import IronPetCore

final class VoiceGateTests: XCTestCase {
    private struct Stub: VoiceGateClassifier {
        var answer: Result<[Float], Error>
        func probabilities(for tokens: VoiceGateTokens) async throws -> [Float] { try answer.get() }
    }

    private struct Down: Error {}

    private func gate(_ probs: [Float]) -> VoiceGate { VoiceGate(classifier: Stub(answer: .success(probs))) }

    // S63
    func testTheVerdictNamesTheLabelTheConfidenceAndTheBasis() async {
        let none = await gate([0.99, 0, 0.01]).verdict("um")
        XCTAssertEqual(none, VoiceGateVerdict(basis: .noWords))
        XCTAssertFalse(none.sends)
        XCTAssertFalse(none.stopsReply)
        let noise = await gate([0.02, 0.03, 0.95]).verdict("the weather is nice")
        XCTAssertEqual(noise.basis, .model)
        XCTAssertEqual(noise.label, .noise)
        XCTAssertEqual(noise.confidence, 0.95)
        XCTAssertFalse(noise.sends)
        XCTAssertFalse(noise.stopsReply)
        let command = await gate([0.93, 0.03, 0.04]).verdict("open Safari")
        XCTAssertTrue(command.sends)
        XCTAssertTrue(command.stopsReply)
        let weak = await gate([0.30, 0.30, 0.40]).verdict("open Safari")
        XCTAssertTrue(weak.sends)
        XCTAssertFalse(weak.stopsReply)
        let throwing = await VoiceGate(classifier: Stub(answer: .failure(Down()))).verdict("open Safari")
        XCTAssertEqual(throwing, VoiceGateVerdict(basis: .noModel))
        let missing = await VoiceGate().verdict("open Safari")
        XCTAssertEqual(missing.basis, .noModel)
        XCTAssertTrue(missing.sends)
        XCTAssertTrue(missing.stopsReply)
    }

    func testACommandOrQuestionAtTheThresholdStopsTheReply() async {
        let command = await gate([0.89, 0.05, 0.06]).stopsReply("stop reading")
        let question = await gate([0.02, 0.95, 0.03]).stopsReply("what time is it")
        XCTAssertTrue(command)
        XCTAssertTrue(question)
    }

    func testNoiseOrALowConfidenceLetsTheReplyContinue() async {
        let noise = await gate([0.02, 0.03, 0.95]).stopsReply("the weather is nice today")
        let unsure = await gate([0.80, 0.10, 0.10]).stopsReply("the weather is nice today")
        XCTAssertFalse(noise)
        XCTAssertFalse(unsure)
    }

    func testFillerOnlyTextNeverReachesTheModel() async {
        let fallback = VoiceGate()
        for filler in ["um", "Uh, um.", "ähm", "hmm", "", "."] {
            let stops = await gate([0.99, 0, 0.01]).stopsReply(filler)
            let sends = await gate([0.99, 0, 0.01]).sends(filler)
            let fallbackStops = await fallback.stopsReply(filler)
            XCTAssertFalse(stops, filler)
            XCTAssertFalse(sends, filler)
            XCTAssertFalse(fallbackStops, filler)
        }
    }

    func testAMessageIsDroppedOnlyForNoiseAtTheThreshold() async {
        let noise = await gate([0.03, 0.02, 0.95]).sends("the weather is nice today")
        let weakNoise = await gate([0.03, 0.30, 0.67]).sends("the weather is nice today")
        let command = await gate([0.95, 0.02, 0.03]).sends("open Safari")
        let weakCommand = await gate([0.50, 0.20, 0.30]).sends("open Safari")
        XCTAssertFalse(noise)
        XCTAssertTrue(weakNoise)
        XCTAssertTrue(command)
        XCTAssertTrue(weakCommand)
    }

    func testWithoutAModelAnyRealWordDecides() async {
        let none = VoiceGate(unavailableReason: "the model is missing")
        let stops = await none.stopsReply("stop reading")
        let sends = await none.sends("stop reading")
        XCTAssertTrue(stops)
        XCTAssertTrue(sends)
    }

    func testAFailingModelFallsBackToTheWords() async {
        let broken = VoiceGate(classifier: Stub(answer: .failure(Down())))
        let stops = await broken.stopsReply("stop reading")
        let sends = await broken.sends("the weather is nice")
        let um = await broken.stopsReply("um")
        XCTAssertTrue(stops)
        XCTAssertTrue(sends)
        XCTAssertFalse(um)
        let wrongShape = VoiceGate(classifier: Stub(answer: .success([1])))
        let shaped = await wrongShape.stopsReply("stop reading")
        XCTAssertTrue(shaped)
    }
}
