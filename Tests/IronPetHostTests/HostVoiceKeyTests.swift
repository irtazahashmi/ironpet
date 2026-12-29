import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

private final class VoiceStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [(path: String, authorization: String?)] = []
    private static let lock = NSLock()

    static func reset() { lock.withLock { requests = [] } }
    static var transcriptions: [(path: String, authorization: String?)] { lock.withLock { requests.filter { $0.path == "/v1/audio/transcriptions" } } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.requests.append((request.url?.path ?? "", request.value(forHTTPHeaderField: "Authorization"))) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"text":"hello","segments":[]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Counts the reads that ask to prompt. A plain read goes through as non-prompting, as on the host's own store.
private final class RecordingStore: SecretStore, @unchecked Sendable {
    let inner = InMemorySecretStore()
    private let lock = NSLock()
    private var prompting = 0

    var promptingReads: Int { lock.withLock { prompting } }

    func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: false) }
    func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        if allowingPrompt { lock.withLock { prompting += 1 } }
        return try inner.get(service: service, account: account)
    }
    func set(_ value: Data, service: String, account: String) throws { try inner.set(value, service: service, account: account) }
    func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
    func accounts(service: String) throws -> [String] { try inner.accounts(service: service) }
}

/// A phone voice note reaches the voice server with the key selected for Voice, also after a restart.
@MainActor
final class HostVoiceKeyTests: XCTestCase {
    private var hosts: [HostApp] = []
    private var savedConfig: Config?
    private var savedRegistry: AgentRegistry?

    override func setUp() async throws {
        savedConfig = ConfigStore.shared.config
        savedRegistry = AgentRegistry.live
        ConfigStore.shared.update {
            $0.apiKeys = Config.APIKeyList()
            $0.voice.enabled = true
            $0.voice.provider = .server
            $0.voice.baseUrl = "http://stub.test/v1"
        }
        VoiceStub.reset()
    }

    override func tearDown() async throws {
        for host in hosts { await host.stop() }
        hosts = []
        // Every host sets the process-wide registry. In one test process it would reach the tests that run after this class.
        AgentRegistry.live = savedRegistry
        if let savedConfig { ConfigStore.shared.update { $0 = savedConfig } }
    }

    private func host(_ store: SecretStore) throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Voice key host", autoAllowPairing: true), secrets: store)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VoiceStub.self]
        app.api.voice.session = URLSession(configuration: configuration)
        hosts.append(app)
        return app
    }

    private func note() -> TranscribeRequest {
        let tone = (0..<16_000).map { Int16(8_000 * sin(Double($0) * 0.2)) }
        return TranscribeRequest(audio: WAV.encode(tone))
    }

    // S1, S4
    func testTheVoiceNoteCarriesTheKeySelectedForVoice() async throws {
        let store = RecordingStore()
        let app = try host(store)
        _ = try app.apiKeys.add(title: "Voice server", value: "sk-voice-1", use: .voice)
        XCTAssertTrue(app.api.voice.voiceKey.store as AnyObject === store)
        XCTAssertTrue(app.api.voice.voiceKey.keys === app.apiKeys)
        XCTAssertEqual(app.api.voice.voiceKey.load(), "sk-voice-1")

        _ = try await app.api.voice.transcribe(note())
        let seen = VoiceStub.transcriptions
        XCTAssertFalse(seen.isEmpty)
        XCTAssertEqual(Set(seen.map { $0.authorization ?? "" }), ["Bearer sk-voice-1"])
    }

    // S2
    func testTheKeySurvivesARestartWithoutAPrompt() async throws {
        let store = RecordingStore()
        let first = try host(store)
        _ = try first.apiKeys.add(title: "Voice server", value: "sk-voice-2", use: .voice)
        await first.stop()
        hosts.removeAll()

        let second = try host(store)
        _ = try await second.api.voice.transcribe(note())
        let seen = VoiceStub.transcriptions
        XCTAssertFalse(seen.isEmpty)
        XCTAssertEqual(Set(seen.map { $0.authorization ?? "" }), ["Bearer sk-voice-2"])
        XCTAssertEqual(store.promptingReads, 0, "reading the key never asks the user")
    }

    // S3
    func testNoKeyMeansNoAuthorizationHeader() async throws {
        let app = try host(RecordingStore())
        _ = try await app.api.voice.transcribe(note())
        let seen = VoiceStub.transcriptions
        XCTAssertFalse(seen.isEmpty)
        XCTAssertTrue(seen.allSatisfy { $0.authorization == nil })
    }
}
