import CoreML
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The bundled model, compiled from the repository's `.mlpackage` as `bundle.sh` does, against the fixture the conversion wrote.
final class CoreMLVoiceGateTests: XCTestCase {
    private struct Row: Decodable {
        let text: String
        let probs: [Float]
        let label: String
        let stops: Bool
    }

    private var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/voice-gate")
    }

    func testEverySentenceOfTheFixtureGetsTheSameLabelAndProbabilities() async throws {
        let compiled = try await MLModel.compileModel(at: folder.appendingPathComponent("VoiceGate.mlpackage"))
        let classifier = CoreMLVoiceGate(modelURL: compiled)
        let tokenizer = try VoiceGateTokenizer(tokenizerJSON: Data(contentsOf: folder.appendingPathComponent("tokenizer.json")),
                                               configJSON: Data(contentsOf: folder.appendingPathComponent("config.json")))
        let fixture = folder.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tests/IronPetCoreTests/Fixtures/voice-gate-parity.json")
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: fixture))
        XCTAssertGreaterThanOrEqual(rows.count, 50)
        for row in rows {
            let probs = try await classifier.probabilities(for: tokenizer.encode(row.text))
            XCTAssertEqual(probs.count, 3)
            let top = probs.indices.max { probs[$0] < probs[$1] } ?? 0
            XCTAssertEqual(tokenizer.labels[top], row.label, row.text)
            for (got, want) in zip(probs, row.probs) { XCTAssertEqual(got, want, accuracy: 0.02, row.text) }
            XCTAssertEqual(top < 2 && probs[top] >= VoiceGate.threshold, row.stops, row.text)
        }
    }

    func testAMissingModelFolderTurnsTheGateOffWithAReason() async {
        let gate = CoreMLVoiceGate.bundled(in: URL(fileURLWithPath: "/nonexistent/voice-gate"))
        XCTAssertNil(gate.classifier)
        XCTAssertNotNil(gate.unavailableReason)
        let stops = await gate.stopsReply("stop reading")
        XCTAssertTrue(stops, "a real word decides alone")
    }
}
