import XCTest
@testable import IronPetCore

/// The shared fixture of the voice gate: sentences with the token ids the Python `tokenizers` library gives and the probabilities
/// of the Core ML model. `scripts/voice_gate_fixture.py` writes it.
struct VoiceGateFixtureRow: Decodable {
    let text: String
    let ids: [Int32]
    let probs: [Float]
    let label: String
    let stops: Bool
}

enum VoiceGateFixture {
    /// The repository folder of the model files.
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources/voice-gate")

    static func rows() throws -> [VoiceGateFixtureRow] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/voice-gate-parity", withExtension: "json"))
        return try JSONDecoder().decode([VoiceGateFixtureRow].self, from: Data(contentsOf: url))
    }

    static func tokenizer() throws -> VoiceGateTokenizer {
        try VoiceGateTokenizer(tokenizerJSON: Data(contentsOf: folder.appendingPathComponent("tokenizer.json")),
                               configJSON: Data(contentsOf: folder.appendingPathComponent("config.json")))
    }
}

final class VoiceGateTokenizerTests: XCTestCase {
    func testEveryFixtureSentenceGetsThePythonTokenIds() throws {
        let tokenizer = try VoiceGateFixture.tokenizer()
        let rows = try VoiceGateFixture.rows()
        XCTAssertGreaterThanOrEqual(rows.count, 50)
        for row in rows {
            let tokens = tokenizer.encode(row.text)
            let used = tokens.mask.firstIndex(of: 0) ?? tokens.mask.count
            XCTAssertEqual(Array(tokens.ids.prefix(used)), row.ids, "\"\(row.text.prefix(40))\"")
            XCTAssertEqual(tokens.ids.count, 64)
            XCTAssertTrue(tokens.ids.suffix(from: used).allSatisfy { $0 == 1 }, "padding is the pad id")
        }
    }

    func testTheFixtureHoldsTheSpecialAndCutCases() throws {
        let rows = try VoiceGateFixture.rows()
        XCTAssertTrue(rows.contains { $0.ids.count == 64 }, "a sentence is cut at 64 tokens, `</s>` last")
        XCTAssertEqual(rows.first { $0.text.isEmpty }?.ids, [0, 2], "an empty sentence is `<s>` and `</s>`")
        for row in rows {
            XCTAssertEqual(row.ids.first, 0)
            XCTAssertEqual(row.ids.last, 2)
        }
    }

    func testTheLabelsAndLengthComeFromTheConfig() throws {
        let tokenizer = try VoiceGateFixture.tokenizer()
        XCTAssertEqual(tokenizer.labels, ["command", "question", "noise"])
        XCTAssertEqual(tokenizer.maxLength, 64)
    }
}
