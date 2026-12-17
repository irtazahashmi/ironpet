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

    func testThePillNoticeNamesTheRecorderFallbackPerState() {
        XCTAssertEqual(DesktopSTT.pillNotice(.device, parakeet: .missing), "Speech model not downloaded, using the slower recorder")
        XCTAssertEqual(DesktopSTT.pillNotice(.device, parakeet: .downloading), "Speech model still downloading, using the slower recorder")
        XCTAssertEqual(DesktopSTT.pillNotice(.device, parakeet: .failed("x")), "Speech model failed to download, using the slower recorder")
        XCTAssertNil(DesktopSTT.pillNotice(.device, parakeet: .ready))
        XCTAssertNil(DesktopSTT.pillNotice(.device, parakeet: .preparing))
    }

    func testAServerEngineHasNoRecorderFallbackNotice() {
        for state in [DesktopSTT.ParakeetState.missing, .downloading, .failed("x"), .ready] {
            XCTAssertNil(DesktopSTT.pillNotice(server("https://speech.example.com"), parakeet: state))
        }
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
