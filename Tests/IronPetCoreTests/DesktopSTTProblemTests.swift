import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import IronPetCore

/// S29 and S32: what the pill and the settings section say when speech to text cannot start as asked.
final class DesktopSTTProblemTests: XCTestCase {
    private func server(_ url: String) -> DesktopSTT.Engine { .server(baseURL: url, model: "whisper-1") }

    func testAServerWithoutAnAddressAsksForOne() {
        XCTAssertEqual(DesktopSTT.problem(server(""), parakeet: .ready), "Set the speech server address in Settings, Desktop agent.")
    }

    func testAnAddressWithoutAKnownSchemeOrHostHasItsOwnMessage() {
        for url in ["example.com:8080", "ftp://example.com", "http://", "localhost"] {
            let message = DesktopSTT.problem(server(url), parakeet: .ready)
            XCTAssertEqual(message, "The speech server address needs http:// or https:// at the start: \(url)", url)
        }
    }

    func testAGoodAddressNeedsAKeyOnlyWhenTheServerRequiresOne() {
        XCTAssertNil(DesktopSTT.problem(server("https://speech.example.com/v1"), parakeet: .missing, hasKeyIfRequired: true))
        XCTAssertNil(DesktopSTT.problem(server("HTTP://10.0.0.5:9000"), parakeet: .missing))
        let noKey = DesktopSTT.problem(server("https://speech.example.com/v1"), parakeet: .ready, hasKeyIfRequired: false)
        XCTAssertEqual(noKey?.hasPrefix("No API key for the speech server."), true, noKey ?? "nil")
    }

    func testTheServerPathIgnoresTheStateOfTheLocalModel() {
        XCTAssertNil(DesktopSTT.problem(server("https://speech.example.com"), parakeet: .failed("disk full")))
    }

    func testTheDeviceEngineReportsEachParakeetState() {
        XCTAssertNil(DesktopSTT.problem(.device, parakeet: .ready))
        XCTAssertEqual(DesktopSTT.problem(.device, parakeet: .preparing), "Preparing\u{2026}")
        XCTAssertEqual(DesktopSTT.problem(.device, parakeet: .failed("disk full")), "The speech model failed to download: disk full")
        XCTAssertEqual(DesktopSTT.problem(.device, parakeet: .missing)?.contains("not downloaded"), true)
        XCTAssertEqual(DesktopSTT.problem(.device, parakeet: .downloading)?.contains("still downloading"), true)
    }

    func testNoMessageMentionsTheSlowerRecorder() {
        for state in [DesktopSTT.ParakeetState.missing, .downloading, .preparing, .failed("x")] {
            XCTAssertEqual(DesktopSTT.problem(.device, parakeet: state)?.contains("recorder"), false, "\(state)")
        }
    }

    // S17: what the shortcut does with the engine as it is.
    func testTheShortcutListensWhenTheModelIsReady() {
        XCTAssertEqual(DesktopListenStart.decide(engine: .device, parakeet: .ready), .listen)
    }

    func testTheShortcutTurnsOnAndWaitsWhileTheModelPrepares() {
        XCTAssertEqual(DesktopListenStart.decide(engine: .device, parakeet: .preparing), .waitForModel)
    }

    func testAMissingDownloadingOrFailedModelSaysOneLineAndDoesNotTurnOn() {
        for state in [DesktopSTT.ParakeetState.missing, .downloading, .failed("disk full")] {
            guard case .problem(let line) = DesktopListenStart.decide(engine: .device, parakeet: state) else { return XCTFail("\(state)") }
            XCTAssertFalse(line.contains("\n"), "one line")
        }
        guard case .problem(let missing) = DesktopListenStart.decide(engine: .device, parakeet: .missing) else { return XCTFail() }
        XCTAssertTrue(missing.contains("Settings, Desktop agent"), missing)
    }

    func testAServerListensWhateverTheLocalModelDoes() {
        XCTAssertEqual(DesktopListenStart.decide(engine: server("https://speech.example.com"), parakeet: .missing), .listen)
        guard case .problem = DesktopListenStart.decide(engine: server(""), parakeet: .ready) else { return XCTFail() }
    }

    func testTheServerTailSilenceNeverExceedsTheEndPause() {
        XCTAssertEqual(DesktopServerTranscriber.silence(endPause: 1.2), DesktopServerTranscriber.defaultSilence)
        XCTAssertEqual(DesktopServerTranscriber.silence(endPause: 0.4), 0.4)
        for pause in stride(from: 0.3, through: 2.0, by: 0.1) { XCTAssertLessThanOrEqual(DesktopServerTranscriber.silence(endPause: pause), pause) }
    }

    func testEachConnectionErrorGetsAPlainMessage() {
        let cases: [(URLError.Code, String)] = [
            (.cannotFindHost, "Cannot find the speech server."), (.dnsLookupFailed, "Cannot find the speech server."),
            (.cannotConnectToHost, "Cannot connect to the speech server."), (.networkConnectionLost, "Cannot connect to the speech server."),
            (.notConnectedToInternet, "Cannot connect to the speech server."),
            (.timedOut, "The speech server did not answer in time."),
            (.unsupportedURL, "The speech server address needs http:// or https:// at the start."),
        ]
        for (code, prefix) in cases {
            XCTAssertEqual(DesktopSTT.serverFailure(URLError(code)).hasPrefix(prefix), true, "\(code.rawValue)")
        }
    }

    func testAnyOtherErrorQuotesItsDescription() {
        let message = DesktopSTT.serverFailure(URLError(.badServerResponse))
        XCTAssertTrue(message.hasPrefix("The speech server did not answer: "), message)
        XCTAssertTrue(message.hasSuffix("Check the address and key under Settings, Desktop agent."), message)
        struct Odd: LocalizedError { var errorDescription: String? { "odd failure" } }
        XCTAssertTrue(DesktopSTT.serverFailure(Odd()).contains("odd failure"))
    }
}
