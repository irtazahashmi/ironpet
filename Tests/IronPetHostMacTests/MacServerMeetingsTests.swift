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
        XCTAssertTrue((regenerator.diarizer as? TrackedDiarizer)?.inner is FluidDiarizer, "the Mac diarizer is FluidAudio behind the footprint log")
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

    // MARK: Recorder (S4, S7)

    private func tone(_ name: String, seconds: Int, in dir: URL) throws -> URL {
        let samples = (0..<(seconds * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
        let url = dir.appendingPathComponent(name)
        try WAV.encode(samples).write(to: url)
        return url
    }

    private func started() async throws -> HostApp {
        _ = Self.root
        let realRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ironpet").standardizedFileURL.path
        guard Paths.root.standardizedFileURL.path != realRoot else { throw XCTSkip("Paths.root is the real \(realRoot).") }
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Recorder host", autoAllowPairing: true))
        MacHostExtras.install(on: app)
        try await app.start()
        host = app
        return app
    }

    /// S4: the server records two fake tracks, writes the meeting, makes the transcript, and names the speaker that the fake call window shows.
    func testTheServerRecordsFakeTracksAndNamesTheSpeakerFromTheCallWindow() async throws {
        let app = try await started()
        let controller = try XCTUnwrap(MacServerMeetings.recorder, "the host attached no recorder")
        XCTAssertTrue(app.api.meetings.recordingSupported)
        controller.isEnabled = { true }
        controller.meetingConfig = { var m = Config.Meetings(); m.autoSummary = false; return m }
        controller.recogniseSpeakers = { true }
        controller.speakerModelsReady = { true }
        controller.diarizer = TwoVoices()
        controller.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SegmentsStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        let work = Self.root.appendingPathComponent("tracks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try controller.startTest(mic: try tone("mic.wav", seconds: 14, in: work), them: try tone("them.wav", seconds: 14, in: work),
                                 appName: "Zoom", lengths: .test(6), rosterReader: FakeZoom(speaker: "Ines Duarte"))
        for _ in 0..<200 where controller.phase != .recording { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(controller.phase, .recording)
        for _ in 0..<100 where controller.currentSpeaker == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(controller.currentSpeaker, "Ines Duarte")
        let state = try await state(of: app)
        XCTAssertEqual(state["phase"] as? String, "recording")
        XCTAssertEqual(state["app_name"] as? String, "Zoom")
        XCTAssertEqual(state["current_speaker"] as? String, "Ines Duarte")
        XCTAssertEqual(state["recording_supported"] as? Bool, true)
        XCTAssertEqual((state["tracks"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, ["Me", "Them"])
        XCTAssertNotNil(state["elapsed_seconds"] as? Int)
        try await Task.sleep(for: .seconds(8))
        controller.stop()
        for _ in 0..<600 where controller.phase != .done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(controller.phase, .done)
        let folder = try XCTUnwrap(controller.folder)
        // The finished call is compressed in the background (#1319): the two tracks become one stereo file and the WAV chunks go.
        func chunks() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".wav") } }
        for _ in 0..<100 where !chunks().isEmpty || !FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio.m4a").path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(chunks().isEmpty, "the WAV chunks are deleted")
        XCTAssertEqual(AACMeetingAudio().inspect(folder.appendingPathComponent("audio.m4a"))?.channels, 2, "the mic and them tracks are kept as one stereo file")
        let transcript = try XCTUnwrap(MeetingStore.readTranscript(folder))
        XCTAssertTrue(transcript.contains("Ines Duarte"), transcript)
    }

    private func state(of app: HostApp) async throws -> [String: Any] {
        let phone = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "A phone", nodeID: nil, kind: .phone, pollInterval: .milliseconds(50)).run()
        let port = try XCTUnwrap(app.server.port)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/meetings/state")))
        request.setValue("Bearer \(phone.token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// S7: a phone gets 404 for the start route and the state as before. The desktop app on this computer reaches the recorder.
    func testOnlyTheDesktopAppOnThisComputerCanStartARecording() async throws {
        let app = try await started()
        let controller = try XCTUnwrap(MacServerMeetings.recorder)
        controller.isEnabled = { true }
        controller.runningApps = { [] }
        let phone = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "A phone", nodeID: nil, kind: .phone, pollInterval: .milliseconds(50)).run()
        let desktop = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "The desktop app", nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
        let refused = try await send(app, phone.token, "POST", "/v1/meetings/start", json: ["app": "room"])
        XCTAssertEqual(refused, 404)
        XCTAssertEqual(controller.phase, .idle)
        let unknown = try await send(app, desktop.token, "POST", "/v1/meetings/start", json: ["app": "com.example.none"])
        XCTAssertEqual(unknown, 400, "the desktop app reaches the recorder, which knows no such app")
        let anonymous = try await send(app, "none", "POST", "/v1/meetings/start")
        XCTAssertEqual(anonymous, 401)
        let state = try await send(app, phone.token, "GET", "/v1/meetings/state")
        XCTAssertEqual(state, 200)
    }
}
