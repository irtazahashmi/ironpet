#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import IronPetKit
import XCTest
@testable import IronPetCore

/// A fake speech API that answers every request with one status and body, and records the Authorization header it saw.
private final class FakeSpeechAPI: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = #"{"text":""}"#
    nonisolated(unsafe) static var authorization: String?
    nonisolated(unsafe) static var path: String?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.authorization = request.value(forHTTPHeaderField: "Authorization")
        Self.path = request.url?.path
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class OnboardingVoiceTests: XCTestCase {
    private var check: VoiceAPICheck!

    override func setUp() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeSpeechAPI.self]
        check = VoiceAPICheck(session: URLSession(configuration: configuration), timeout: 5)
        FakeSpeechAPI.status = 200
        FakeSpeechAPI.body = #"{"text":""}"#
        FakeSpeechAPI.authorization = nil
        FakeSpeechAPI.path = nil
    }

    // MARK: S3 the API check

    func testWrongKeyGivesAnErrorThatNamesTheStatusAndTheKey() async {
        FakeSpeechAPI.status = 401
        FakeSpeechAPI.body = #"{"error":{"message":"Incorrect API key"}}"#
        let error = await check.run(baseURL: "https://api.example.com/v1", model: "whisper-1", apiKey: "sk-bad")
        let message = try? XCTUnwrap(error)
        XCTAssertTrue(message?.contains("401") == true, "\(String(describing: error))")
        XCTAssertTrue(message?.contains("check the API key") == true)
        XCTAssertEqual(FakeSpeechAPI.authorization, "Bearer sk-bad")
        XCTAssertEqual(FakeSpeechAPI.path, "/v1/audio/transcriptions")
    }

    func testServerErrorIsReported() async {
        FakeSpeechAPI.status = 500
        FakeSpeechAPI.body = "boom"
        let error = await check.run(baseURL: "https://api.example.com/v1", model: "whisper-1", apiKey: nil)
        XCTAssertTrue(error?.contains("500") == true)
    }

    func testAcceptedClipPassesAndAnEmptyKeySendsNoHeader() async {
        let error = await check.run(baseURL: "http://localhost:8000/v1/", model: "whisper-1", apiKey: "  ")
        XCTAssertNil(error)
        XCTAssertNil(FakeSpeechAPI.authorization)
    }

    func testBadAddressFailsBeforeAnyRequest() async {
        for text in ["", "not a url", "ftp://example.com", "https://"] {
            let error = await check.run(baseURL: text, model: "whisper-1", apiKey: "k")
            XCTAssertNotNil(error, text)
        }
        XCTAssertNil(FakeSpeechAPI.path)
    }

    func testBaseURLIsTrimmed() {
        XCTAssertEqual(OnboardingVoice.parseBaseURL("  https://api.openai.com/v1/ ")?.absoluteString, "https://api.openai.com/v1")
        XCTAssertNil(OnboardingVoice.parseBaseURL("api.openai.com"))
    }

    func testOpenAIGetsItsOwnModelNamesAndOtherHostsKeepTheirs() throws {
        let openAI = try XCTUnwrap(OnboardingVoice.models(for: URL(string: "https://api.openai.com/v1")!))
        XCTAssertEqual(openAI, OnboardingVoice.APIModels(transcription: "whisper-1", speech: "tts-1", voice: "alloy"))
        XCTAssertNil(OnboardingVoice.models(for: URL(string: "http://localhost:8000/v1")!))
    }

    // MARK: S4 skipping, and the ready screen

    func testSkippingVoiceShowsSetUpInSettingsOnTheReadySummary() {
        var flow = OnboardingFlow(steps: [.welcome, .voice, .ready])
        flow.next()
        XCTAssertEqual(flow.current, .voice)
        flow.skip()
        XCTAssertEqual(flow.current, .ready)
        let row = flow.summary.first { $0.step == .voice }
        XCTAssertNotNil(row)
        XCTAssertNil(row?.detail)
        XCTAssertEqual(row?.settingsPage, "voice")
    }

    func testAnsweredVoiceShowsItsAnswerWithNoLink() {
        var flow = OnboardingFlow(steps: [.welcome, .voice, .ready])
        flow.next()
        flow.answer(OnboardingVoice.onDeviceAnswer)
        flow.next()
        let row = flow.summary.first { $0.step == .voice }
        XCTAssertEqual(row?.detail, "On this Mac")
        XCTAssertNil(row?.settingsPage)
    }

    // MARK: S2 the ready screen follows the background download

    func testReadyDetailFollowsTheDownload() {
        let answer = OnboardingVoice.onDeviceAnswer
        XCTAssertEqual(OnboardingVoice.readyDetail(answer: answer, status: .downloading(fraction: 0.674)), "On this Mac · downloading 67%")
        XCTAssertEqual(OnboardingVoice.readyDetail(answer: answer, status: .ready), "On this Mac · ready")
        XCTAssertTrue(OnboardingVoice.readyDetail(answer: answer, status: .failed).contains("download failed"))
        XCTAssertEqual(OnboardingVoice.readyDetail(answer: answer, status: nil), "On this Mac")
    }

    func testReadyDetailLeavesAnApiAnswerAlone() {
        let answer = OnboardingVoice.apiAnswer(baseURL: URL(string: "https://api.openai.com/v1")!)
        XCTAssertEqual(answer, "Speech API · api.openai.com")
        XCTAssertTrue(OnboardingVoice.isAPIAnswer(answer))
        XCTAssertEqual(OnboardingVoice.readyDetail(answer: answer, status: .ready), answer)
    }
}
