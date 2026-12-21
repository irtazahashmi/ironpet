import XCTest
@testable import IronPetCore

@MainActor
final class AgentSpeechScreenTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)

    private func screen(playing: String? = nil) -> AgentSpeechScreen {
        let echo = DesktopEchoGuard()
        if let playing { echo.began(playing, at: now.addingTimeInterval(-1)) }
        return AgentSpeechScreen(echo: echo)
    }

    private func outcome(_ text: String, playing: String? = nil, answers: Bool = false) -> AgentSpeechScreen.Outcome {
        screen(playing: playing).screen(text, from: now.addingTimeInterval(-1.5), to: now, path: "test", answersQuestion: answers)
    }

    func testTheAppsOwnLineIsDropped() {
        XCTAssertEqual(outcome("The build finished with two warnings.", playing: "The build finished with two warnings."), .drop(.echo))
    }

    func testRealSpeechOverALineIsKept() {
        XCTAssertEqual(outcome("move the review to Thursday", playing: "The build finished with two warnings."), .keep)
    }

    func testAPhantomIsDroppedUnlessItAnswersAQuestion() {
        XCTAssertEqual(outcome("Okay."), .drop(.phantom))
        XCTAssertEqual(outcome("thank you"), .drop(.phantom))
        XCTAssertEqual(outcome("okay", answers: true), .keep)
    }

    func testASoundWithNoWordsIsDropped() {
        XCTAssertEqual(outcome("um"), .drop(.noWords))
    }

    func testAStopWordIsNotMutedUnlessTheLineStartsWithIt() {
        XCTAssertEqual(outcome("stop", playing: "The build finished with two warnings."), .keep)
    }

    func testTheLiveTranscriberReturnsNothingForMadeUpTextOnSilence() async throws {
        struct Fake: DesktopLiveTranscribing {
            func transcribe(_ samples: [Float]) async throws -> String { "Thank you for watching" }
        }
        let silence = [Float](repeating: 0, count: 16_000)
        let text = try await CleanedLiveTranscriber(Fake()).transcribe(silence)
        XCTAssertEqual(text, "")
        let speech = (0..<16_000).map { Float(sin(Double($0) * 0.1)) * 0.3 }
        let kept = try await CleanedLiveTranscriber(Fake()).transcribe(speech)
        XCTAssertEqual(kept, "Thank you for watching")
    }
}
