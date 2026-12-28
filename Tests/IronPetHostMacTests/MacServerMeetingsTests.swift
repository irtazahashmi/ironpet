import Foundation
import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetHostKit
@testable import IronPetMacServer

private final class SegmentsStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"text":"Ship on Friday. Fine by me.","segments":[{"start":0,"end":4,"text":"Ship on Friday."},{"start":6,"end":10,"text":"Fine by me."}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Two voices, one in the first seconds and one in the last, with embeddings that differ.
private struct TwoVoices: SpeakerDiarizing {
    func diarize(wav: URL) async throws -> ChunkDiarization {
        var first = [Float](repeating: 0, count: 256), second = first
        first[0] = 1
        second[1] = 1
        return ChunkDiarization(speakers: [ChunkSpeaker(localId: "1", embedding: first, turns: [0...5]),
                                           ChunkSpeaker(localId: "2", embedding: second, turns: [5.5...11])])
    }
}

/// S1 of the meetings task: a recording uploaded to the Mac server through `/v1/meeting-uploads` gets a transcript with two speakers
/// and a summary. The speech model, the diarizer's model and the summary agent are replaced by stubs, so the test needs no download.
@MainActor
final class MacServerMeetingsTests: XCTestCase {
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-mac-meetings-\(UUID().uuidString)")
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setenv("IRONPET_ROOT", root.appendingPathComponent("data").path, 1) }
        return root
    }()

    private var host: HostApp?

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    func testTheMeetingsExtensionIsRegisteredWithTheMacExtras() async throws {
        XCTAssertTrue(MacHostExtras.extensions.contains { $0.name == "meetings" })
    }

    private func send(_ app: HostApp, _ token: String, _ method: String, _ path: String, json: [String: Any]? = nil, bytes: Data? = nil) async throws -> Int {
        let port = try XCTUnwrap(app.server.port)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let bytes { request.httpBody = bytes }
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    func testAnUploadedRecordingGetsATranscriptWithTwoSpeakersAndASummary() async throws {
        _ = Self.root
        let realRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ironpet").standardizedFileURL.path
        guard Paths.root.standardizedFileURL.path != realRoot else { throw XCTSkip("Paths.root is the real \(realRoot).") }
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Meetings host", autoAllowPairing: true))
        MacHostExtras.install(on: app)
        try await app.start()
        host = app
        XCTAssertTrue(app.api.meetings.importer.transcoder is MacAudioTranscoder)
        XCTAssertNotNil(app.api.meetings.audio.encoder)

        let regenerator = app.api.meetings.regenerator
        XCTAssertTrue(regenerator.diarizer is FluidDiarizer)
        regenerator.diarizer = TwoVoices()
        regenerator.recogniseSpeakers = { true }
        regenerator.speakerModelsReady = { true }
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SegmentsStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        regenerator.summarize = { _, _, _, _ in
            return "## Summary\nShip on Friday.\n"
        }

        // Eleven seconds of a tone, compressed as the phone and the Mac compress a recording.
        let work = Self.root.appendingPathComponent("work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let samples = (0..<(11 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
        try WAV.encode(samples).write(to: work.appendingPathComponent("room-001.wav"))
        let m4a = work.appendingPathComponent("standup.m4a")
        try AACMeetingAudio().encode(groups: MeetingAudioChunks.groups(in: work), to: m4a)
        let bytes = try Data(contentsOf: m4a)

        let phone = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "A phone", nodeID: nil, kind: .phone, pollInterval: .milliseconds(50)).run()
        let id = UUID().uuidString
        let begun = try await send(app, phone.token, "POST", "/v1/meeting-uploads", json: ["id": id, "fileName": "standup.m4a", "size": bytes.count])
        XCTAssertEqual(begun, 200)
        let put = try await send(app, phone.token, "PUT", "/v1/meeting-uploads/\(id)?offset=0", bytes: bytes)
        XCTAssertEqual(put, 200)
        let done = try await send(app, phone.token, "POST", "/v1/meeting-uploads/\(id)/complete")
        XCTAssertEqual(done, 200)

        var folder: URL?
        for _ in 0..<200 {
            folder = (try? FileManager.default.contentsOfDirectory(at: Paths.meetings, includingPropertiesForKeys: nil))?
                .first { MeetingStore.readSummary($0) != nil }
            if folder != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let meeting = try XCTUnwrap(folder, "no meeting got a summary: \(String(describing: try? FileManager.default.subpathsOfDirectory(atPath: Paths.meetings.path))), importer \(String(describing: app.api.meetings.importer.lastError)), regen \(app.api.meetings.regenerationErrors) id \(String(describing: app.api.meetings.regenerationID)) progress \(String(describing: app.api.meetings.regenerationProgress)) importing \(app.api.meetings.importer.isImporting) stage \(String(describing: app.api.meetings.importer.stage))")
        let transcript = try XCTUnwrap(MeetingStore.readTranscript(meeting))
        XCTAssertTrue(transcript.contains("Ship on Friday."), transcript)
        XCTAssertTrue(transcript.contains("Fine by me."), transcript)
        XCTAssertTrue(try XCTUnwrap(MeetingStore.readSummary(meeting)).contains("Ship on Friday."))
        XCTAssertTrue(transcript.contains("Speaker 1:") && transcript.contains("Speaker 2:"), transcript)
    }
}
