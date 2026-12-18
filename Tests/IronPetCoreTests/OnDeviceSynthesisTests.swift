import XCTest
@testable import IronPetCore
@testable import IronPetKit

final class OnDeviceSynthesisTests: XCTestCase {
    private struct Boom: LocalizedError { var errorDescription: String? { "postAlbert failed" } }

    private func wav(_ value: Int16, count: Int = 10) -> Data { WAV.encode([Int16](repeating: value, count: count), sampleRate: 24_000) }

    func testLongReplyIsSplitBelowTheLimitAtSentencesThenClauses() {
        let sentence = "This is a fairly ordinary sentence about the build, with a clause, and another clause to follow."
        let reply = (0..<12).map { _ in sentence }.joined(separator: " ") + "\n\n" + (0..<4).map { _ in sentence }.joined(separator: " ")
        XCTAssertGreaterThan(reply.count, 1000)
        let pieces = OnDeviceSynthesis.chunks(of: reply, limit: 170)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= 170 })
        XCTAssertEqual(pieces.joined(separator: " "), OnDeviceSynthesis.prepare(reply))
        XCTAssertTrue(pieces.dropLast().allSatisfy { ".!?,;:".contains($0.last!) }, "pieces end at a sentence or clause mark")
    }

    func testRunOnTextWithoutPunctuationBreaksAtSpacesAndLongWordsAreCut() {
        let words = (0..<60).map { _ in "word" }.joined(separator: " ")
        XCTAssertTrue(OnDeviceSynthesis.chunks(of: words, limit: 50).allSatisfy { $0.count <= 50 && !$0.hasPrefix("rd") })
        let long = String(repeating: "a", count: 120)
        XCTAssertEqual(OnDeviceSynthesis.chunks(of: long, limit: 50).map(\.count), [50, 50, 20])
    }

    func testEmojiURLAndCodeAreRemoved() {
        let text = "Done \u{1F389} see https://example.com/a?b=1 and `rm -rf x`, then ```swift\nlet x = 1\n``` it\u{2019}s \u{4F60}\u{597D} fine."
        XCTAssertEqual(OnDeviceSynthesis.prepare(text), "Done see and, then it's fine.")
    }

    func testPiecesWithNothingToSayAreDropped() {
        XCTAssertEqual(OnDeviceSynthesis.chunks(of: "\u{1F389} ... \u{2014} !!", limit: 50), [])
    }

    func testEveryPieceIsSynthesizedAndJoinedInOrder() async throws {
        var seen: [String] = []
        let result = try await OnDeviceSynthesis.speak("One sentence here. Two sentence here. Three sentence here.", limit: 20, synthesize: { piece in
            seen.append(piece)
            return self.wav(Int16(seen.count))
        }, healthCheck: { XCTFail("not needed") })
        XCTAssertEqual(seen, ["One sentence here.", "Two sentence here.", "Three sentence here."])
        XCTAssertEqual(WAV.samples(of: result.audio), (1...3).flatMap { [Int16](repeating: Int16($0), count: 10) })
        XCTAssertTrue(result.failures.isEmpty)
    }

    func testOneFailingPieceIsSkippedNamedAndNotRetried() async throws {
        var calls = 0
        let result = try await OnDeviceSynthesis.speak("Alpha one here. Beta two here. Gamma three here.", limit: 20, synthesize: { piece in
            calls += 1
            if piece.hasPrefix("Beta") { throw Boom() }
            return self.wav(7)
        }, healthCheck: { XCTFail("other pieces played, so the model is fine") })
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(result.failures, [.init(length: 14, reason: "postAlbert failed")])
        XCTAssertEqual(WAV.samples(of: result.audio).count, 20)
    }

    func testEveryPieceFailingWithAHealthyModelNamesThePieceLength() async {
        do {
            _ = try await OnDeviceSynthesis.speak("Alpha one here.", limit: 50, synthesize: { _ in throw Boom() }, healthCheck: {})
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .textFailed("a piece of 15 characters could not be spoken: postAlbert failed"))
        }
    }

    func testTheTextFailureStillReadsAsAnOnDeviceVoiceFailure() {
        XCTAssertTrue(OnDeviceSpeechError.textFailed("x").errorDescription?.hasPrefix("On-device voice failed:") == true)
    }

    func testTextWithNothingToReadIsATextFailure() async {
        do {
            _ = try await OnDeviceSynthesis.speak("`~/a/b.swift`", limit: 50, synthesize: { _ in Data() }, healthCheck: {})
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .textFailed("There is nothing to read aloud in this text."))
        }
    }

    func testFailureOnShortPlainTextMeansTheModelFailed() async {
        do {
            _ = try await OnDeviceSynthesis.speak("Alpha one here.", limit: 50, synthesize: { _ in throw Boom() }, healthCheck: { throw Boom() })
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .modelFailed("postAlbert failed"))
        }
    }
}
