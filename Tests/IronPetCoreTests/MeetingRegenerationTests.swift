#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import IronPetKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore

/// A transcription server that answers every request with one numbered segment, and can fail on one of them.
private final class NumberedStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requests = 0
    nonisolated(unsafe) private static var _failOn: Int?

    static var requests: Int { lock.lock(); defer { lock.unlock() }; return _requests }
    static func reset(failOn: Int? = nil) { lock.lock(); _requests = 0; _failOn = failOn; lock.unlock() }

    private static func next() -> (number: Int, fail: Bool) {
        lock.lock(); defer { lock.unlock() }
        _requests += 1
        return (_requests, _requests == _failOn)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (number, fail) = Self.next()
        let status = fail ? 500 : 200
        let body = fail ? #"{"error":"boom"}"# : #"{"text":"new words \#(number)","segments":[{"start":0,"end":1,"text":"new words \#(number)"}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// A transcription server that answers request N with the Nth scripted list of (start, text) segments.
private final class ScriptedStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var script: [[(Double, String)]] = []
    nonisolated(unsafe) private static var served = 0

    static func reset(_ script: [[(Double, String)]]) { lock.lock(); self.script = script; served = 0; lock.unlock() }

    private static func next() -> [(Double, String)] {
        lock.lock(); defer { lock.unlock() }
        defer { served += 1 }
        return served < script.count ? script[served] : []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let segments = Self.next().map { #"{"start":\#($0.0),"end":\#($0.0 + 1),"text":"\#($0.1)"}"# }
        let body = #"{"text":"x","segments":[\#(segments.joined(separator: ","))]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Gives the them track one voice, the unit vector on axis 1, for 2 s of every chunk.
private struct OneVoice: SpeakerDiarizing {
    func diarize(wav: URL) async throws -> ChunkDiarization {
        var embedding = [Float](repeating: 0, count: 256)
        embedding[1] = 1
        return ChunkDiarization(speakers: [ChunkSpeaker(localId: "a", embedding: embedding, turns: [0...2])])
    }
}

@MainActor
final class MeetingRegenerationTests: XCTestCase {
    private var root: URL!
    private var folder: URL!
    private var regenerator: MeetingRegenerator!
    private var summaryInputs: [String] = []

    private let oldTranscript = "# Meeting 2026-11-14 14:00 (Zoom)\n[14:00:00] Me: old words\n"
    private let oldSummary = "## Summary\nOld.\n\n## Action items\n- [x] Send the deck. (owner: Me)\n- [ ] Call Sam (owner: Me)\n"
    private let newSummary = "## Summary\nNew.\n\n## Action items\n- [ ] send the DECK (owner: Me)\n- [ ] Book the room (owner: Me)\n"

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-regen-\(UUID().uuidString)")
        folder = root.appendingPathComponent("2026-11-14-1400")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Synthetic audio only: a square wave per chunk, two chunks on each track.
        for name in ["mic-001", "mic-002", "them-001", "them-002"] {
            let samples = (0..<(3 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
            try WAV.encode(samples).write(to: folder.appendingPathComponent("\(name).wav"))
        }
        try oldTranscript.write(to: file("transcript.md"), atomically: true, encoding: .utf8)
        try oldSummary.write(to: file("summary.md"), atomically: true, encoding: .utf8)

        NumberedStub.reset()
        summaryInputs = []
        regenerator = MeetingRegenerator()
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [NumberedStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        regenerator.recogniseSpeakers = { false }
        regenerator.speakerModelsReady = { true }
        regenerator.meetingConfig = { Config.Meetings() }
        regenerator.summarize = { [unowned self] transcript, _, _, _ in
            summaryInputs.append(transcript)
            return newSummary
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private func read(_ name: String) -> String? { try? String(contentsOf: file(name), encoding: .utf8) }
    private func record() throws -> MeetingRecord { try XCTUnwrap(MeetingLibrary.record(folder)) }

    // MARK: S1

    func testFullRegenerationReplacesBothFilesAndKeepsTheOldOnes() async throws {
        let replaced = expectation(description: "replaced")
        var seen: MeetingReplacement?
        regenerator.onReplaced = { seen = $0; replaced.fulfill() }

        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertTrue(ok, regenerator.errors.values.joined())
        await fulfillment(of: [replaced], timeout: 1)

        let transcript = try XCTUnwrap(read("transcript.md"))
        XCTAssertTrue(transcript.hasPrefix("# Meeting 2026-11-14 14:00 (Zoom)\n"), "the header keeps the app")
        XCTAssertEqual(NumberedStub.requests, 4, "every chunk of both tracks is sent")
        for line in ["Me: new words 1", "Them: new words 2", "Me: new words 3", "Them: new words 4"] {
            XCTAssertTrue(transcript.contains(line), line)
        }
        XCTAssertFalse(transcript.contains("old words"))
        XCTAssertTrue(transcript.contains("[14:00:03] Me: new words 3"), "the second chunk starts after the first one's 3 s")
        XCTAssertEqual(summaryInputs, [transcript], "the summary reads the new transcript")
        XCTAssertTrue(try XCTUnwrap(read("summary.md")).contains("New."))
        XCTAssertEqual(read("transcript.prev.md"), oldTranscript)
        XCTAssertEqual(read("summary.prev.md"), oldSummary)
        XCTAssertNil(read("transcript.new.md"))
        XCTAssertNil(read("summary.new.md"))
        XCTAssertEqual(seen?.previousSummary, oldSummary)
        XCTAssertNil(regenerator.activeID)
    }

    func testASecondRegenerationKeepsOnlyOneGenerationOfPreviousFiles() async throws {
        await regenerator.regenerate(try record(), mode: .full)
        let firstTranscript = try XCTUnwrap(read("transcript.md"))
        // The stub keeps counting, so the second run's text differs from the first one's.
        await regenerator.regenerate(try record(), mode: .full)
        XCTAssertEqual(read("transcript.prev.md"), firstTranscript)
        XCTAssertNotEqual(read("transcript.md"), firstTranscript)
        XCTAssertTrue(try XCTUnwrap(read("transcript.md")).contains("new words 5"))
    }

    func testProgressNamesTheChunkAndThenTheSummary() async throws {
        var labels: [String] = []
        regenerator.summarize = { [unowned self] _, _, _, _ in
            labels.append(regenerator.progress?.label ?? "")
            return newSummary
        }
        await regenerator.regenerate(try record(), mode: .full)
        XCTAssertEqual(labels, ["Summarising"])
        XCTAssertEqual(RegenerationProgress(stage: .transcribing(chunk: 2, of: 4)).label, "Transcribing chunk 2 of 4")
        XCTAssertNil(regenerator.progress, "cleared when the run ends")
    }

    func testSpeakerLabellingUsesTheVoiceStoreWhenOn() async throws {
        let key = SymmetricKey(size: .bits256)
        let store = VoiceStore(url: root.appendingPathComponent("voices.enc"), key: { key }, modelId: "test")
        var voice = [Float](repeating: 0, count: 256)
        voice[1] = 1
        store.enroll(name: "Marko", embedding: voice, seconds: 60)
        regenerator.voiceStore = store
        regenerator.diarizer = OneVoice()
        regenerator.recogniseSpeakers = { true }

        await regenerator.regenerate(try record(), mode: .full)
        let transcript = try XCTUnwrap(read("transcript.md"))
        XCTAssertTrue(transcript.contains("Marko: new words 2"), transcript)
        XCTAssertTrue(transcript.contains("Me: new words 1"), "the microphone stays Me")
    }

    // MARK: Speaker echo

    /// A recorded pair on disk: the mic chunk holds the user's words plus the remote line played back about 0.8 s late,
    /// and the them chunk holds the remote lines. The stub answers the mic chunk first, then the them chunk.
    func testRegeneratingAPairWithSpeakerEchoKeepsEachRemoteLineOnce() async throws {
        for name in ["mic-002", "them-002"] { try FileManager.default.removeItem(at: file("\(name).wav")) }
        ScriptedStub.reset([
            [(1, "Can you hear me all right"), (10.8, "so we should ship the fix on thursday"), (22, "Fine, I will send the notes")],
            [(10, "So, we should ship the fix on Thursday."), (15, "Great, talk to you later.")],
        ])
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ScriptedStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertTrue(ok, regenerator.errors.values.joined())
        let transcript = try XCTUnwrap(read("transcript.md"))
        XCTAssertEqual(transcript.components(separatedBy: "ship the fix on").count - 1, 1, transcript)
        XCTAssertTrue(transcript.contains("Them: So, we should ship the fix on Thursday."), transcript)
        XCTAssertTrue(transcript.contains("Me: Can you hear me all right"), transcript)
        XCTAssertTrue(transcript.contains("Me: Fine, I will send the notes"), transcript)
    }

    // MARK: S2

    /// Regenerate and import take the same chunk path as a live meeting, so each chunk runs between a start and an end of the trace
    /// hook, which the Mac uses to log the graphics footprint (issue 1350). A chunk that throws still ends its run.
    func testEachChunkRunsBetweenAStartAndAnEndOfTheTrace() async throws {
        let events = TraceEvents()
        regenerator.trace = { name in
            events.add("start \(name)")
            return { events.add("end \(name)") }
        }
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertTrue(ok)
        XCTAssertEqual(events.all, Array(repeating: ["start meeting.regenerate", "end meeting.regenerate"], count: 4).flatMap { $0 })
    }

    func testAChunkThatFailsStillEndsItsTrace() async throws {
        NumberedStub.reset(failOn: 2)
        let events = TraceEvents()
        regenerator.trace = { name in
            events.add("start \(name)")
            return { events.add("end \(name)") }
        }
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertFalse(ok)
        XCTAssertEqual(events.all.filter { $0.hasPrefix("start") }.count, events.all.filter { $0.hasPrefix("end") }.count)
        XCTAssertFalse(events.all.isEmpty)
    }

    func testAFailingChunkLeavesEverythingAsItWas() async throws {
        NumberedStub.reset(failOn: 2)
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertFalse(ok)
        XCTAssertEqual(read("transcript.md"), oldTranscript)
        XCTAssertEqual(read("summary.md"), oldSummary)
        XCTAssertNil(read("transcript.prev.md"))
        XCTAssertNil(read("summary.prev.md"))
        XCTAssertTrue(summaryInputs.isEmpty, "no summary is run for a transcript that was thrown away")
        let message = try XCTUnwrap(regenerator.errors[try record().id])
        XCTAssertTrue(message.contains("them-001.wav"), message)
        XCTAssertNil(regenerator.activeID)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".new.md") }, [])
    }

    func testAFailingSummaryLeavesTheTranscriptAsItWas() async throws {
        regenerator.summarize = { _, _, _, _ in throw RegenerationError(message: "agent offline") }
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertFalse(ok)
        XCTAssertEqual(read("transcript.md"), oldTranscript)
        XCTAssertEqual(read("summary.md"), oldSummary)
        XCTAssertEqual(regenerator.errors[try record().id], "agent offline")
    }

    func testAnEmptyAnswerReplacesNothing() async throws {
        regenerator.summarize = { _, _, _, _ in "  \n" }
        let result1 = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertFalse(result1)
        XCTAssertEqual(read("summary.md"), oldSummary)
        XCTAssertEqual(read("transcript.md"), oldTranscript)
    }

    func testReplaceRestoresTheFirstFileWhenTheSecondSwapFails() async throws {
        // Moves 1 and 2 swap transcript.md, move 3 starts on summary.md and fails.
        var moves = 0
        let flaky: (URL, URL) throws -> Void = { from, to in
            moves += 1
            if moves == 4 { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: from, to: to)
        }
        XCTAssertThrowsError(try MeetingRegenerator.replace(in: folder, transcript: "new transcript\n", summary: "new summary\n", move: flaky))
        XCTAssertEqual(read("transcript.md"), oldTranscript)
        XCTAssertEqual(read("summary.md"), oldSummary)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".new.md") }, [])
    }

    // MARK: S3

    func testSummaryOnlyDoesNotTranscribeAndOnlyChangesTheSummary() async throws {
        let ok = await regenerator.regenerate(try record(), mode: .summaryOnly)
        XCTAssertTrue(ok)
        XCTAssertEqual(NumberedStub.requests, 0)
        XCTAssertEqual(summaryInputs, [oldTranscript], "the summary reads the transcript that is there")
        XCTAssertEqual(read("transcript.md"), oldTranscript)
        XCTAssertNil(read("transcript.prev.md"))
        XCTAssertTrue(try XCTUnwrap(read("summary.md")).contains("New."))
        XCTAssertEqual(read("summary.prev.md"), oldSummary)
    }

    /// The onboarding Agent step saves the summary agent and model; the summary reads exactly those.
    func testTheSummaryUsesTheAgentAndModelTheOnboardingStepSaved() async throws {
        var config = Config()
        let choice = OnboardingAgentChoice(agent: try XCTUnwrap(AgentCatalog.agent(id: "codex")), chatModel: "gpt-chat", summaryModel: "gpt-mini")
        try await choice.save(setChatAgent: { _ in }, setChatModel: { _ in }, updateConfig: { $0(&config) })
        regenerator.meetingConfig = { config.meetings }
        var seen: Config.Meetings?
        regenerator.summarize = { [unowned self] _, meetings, _, _ in
            seen = meetings
            return newSummary
        }
        let ok = await regenerator.regenerate(try record(), mode: .summaryOnly)
        XCTAssertTrue(ok)
        XCTAssertEqual(seen?.summaryAgent, "codex")
        XCTAssertEqual(seen?.summaryModel, "gpt-mini")
    }

    func testSummaryOnlyWithoutATranscriptSaysSo() async throws {
        try FileManager.default.removeItem(at: file("transcript.md"))
        let result2 = await regenerator.regenerate(try record(), mode: .summaryOnly)
        XCTAssertFalse(result2)
        XCTAssertEqual(regenerator.errors[try record().id], "This meeting has no transcript to summarise.")
    }

    // MARK: S4

    func testATickedItemStaysTickedWhenItsTextComesBack() async throws {
        await regenerator.regenerate(try record(), mode: .summaryOnly)
        let summary = try XCTUnwrap(read("summary.md"))
        XCTAssertTrue(summary.contains("- [x] send the DECK (owner: Me)"), "same text apart from case and the full stop")
        XCTAssertTrue(summary.contains("- [ ] Book the room (owner: Me)"))
        XCTAssertFalse(summary.contains("Call Sam"))
    }

    func testCarryCheckedIgnoresOtherSectionsAndKeepsOpenItemsOpen() async {
        let old = "## Decisions\n- [x] Ship it\n\n## Action items\n- [ ] Call Sam (owner: Me)\n- [X] Pay the invoice (owner: Me, due: Friday)\n"
        let new = "## Decisions\n- [ ] Ship it\n\n## Action items\n- [ ] Call Sam (owner: Me)\n* [ ] pay the invoice (owner: Them)\n"
        XCTAssertEqual(ActionItems.carryChecked(from: old, into: new),
                       "## Decisions\n- [ ] Ship it\n\n## Action items\n- [ ] Call Sam (owner: Me)\n* [x] pay the invoice (owner: Them)\n")
        XCTAssertEqual(ActionItems.carryChecked(from: "## Action items\nNone.\n", into: new), new)
    }

    func testASuggestionThatComesBackIsNotAddedTwice() async {
        let store = TaskStore(database: Database.open(path: nil, migrations: TaskStore.migrations).database)
        let meeting = folder!
        XCTAssertEqual(store.suggest([("Send the deck", nil, nil)], meeting: meeting).count, 1)
        XCTAssertEqual(store.suggest([("send the DECK.", nil, nil), ("Book the room", nil, nil)], meeting: meeting).map(\.title), ["Book the room"])
        XCTAssertEqual(store.suggestions.count, 2)
    }

    // MARK: S5

    func testTheButtonIsDisabledWithAReason() async throws {
        XCTAssertNil(regenerator.unavailableReason(for: try record(), activeFolder: nil))

        XCTAssertEqual(regenerator.unavailableReason(for: try record(), activeFolder: folder),
                       "This meeting is still being recorded or summarised.")

        for name in ["mic-001.wav", "mic-002.wav", "them-001.wav", "them-002.wav"] {
            try FileManager.default.removeItem(at: file(name))
        }
        let silent = try record()
        XCTAssertFalse(silent.hasAudio)
        XCTAssertEqual(regenerator.unavailableReason(for: silent, activeFolder: nil), "This meeting has no saved audio to transcribe again.")
        XCTAssertNil(regenerator.unavailableReason(for: silent, activeFolder: nil, requiresAudio: false))
    }

    func testRegeneratingWithoutAudioDoesNothing() async throws {
        for name in ["mic-001.wav", "mic-002.wav", "them-001.wav", "them-002.wav"] {
            try FileManager.default.removeItem(at: file(name))
        }
        let result3 = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertFalse(result3)
        XCTAssertEqual(read("transcript.md"), oldTranscript)
        XCTAssertEqual(NumberedStub.requests, 0)
    }

    func testOnlyOneRegenerationRunsAtATime() async throws {
        let other = root.appendingPathComponent("2026-11-13-0900")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try WAV.encode([Int16](repeating: 8000, count: WAV.sampleRate)).write(to: other.appendingPathComponent("mic-001.wav"))
        let otherRecord = try XCTUnwrap(MeetingLibrary.record(other))

        let started = expectation(description: "summary started")
        let release = AsyncGate()
        regenerator.summarize = { [unowned self] _, _, _, _ in
            started.fulfill()
            await release.wait()
            return newSummary
        }
        let record = try record()
        let running = Task { await regenerator.regenerate(record, mode: .full) }
        await fulfillment(of: [started], timeout: 5)

        XCTAssertEqual(regenerator.unavailableReason(for: otherRecord, activeFolder: nil), "Another meeting is being regenerated.")
        XCTAssertEqual(regenerator.unavailableReason(for: record, activeFolder: nil), "This meeting is being regenerated.")
        let result4 = await regenerator.regenerate(otherRecord, mode: .full)
        XCTAssertFalse(result4)
        XCTAssertEqual(regenerator.progress?.stage, .summarising)

        await release.open()
        let finished = await running.value
        XCTAssertTrue(finished)
        XCTAssertNil(regenerator.unavailableReason(for: otherRecord, activeFolder: nil))
    }

    // MARK: Folder facts

    func testChunkNames() async {
        XCTAssertEqual(MeetingFolderScan.chunkName("mic-001.wav")?.track, .me)
        XCTAssertEqual(MeetingFolderScan.chunkName("them-012.wav")?.index, 12)
        XCTAssertNil(MeetingFolderScan.chunkName("mic-001.wav.tmp"))
        XCTAssertNil(MeetingFolderScan.chunkName("summary.md"))
        XCTAssertNil(MeetingFolderScan.chunkName("other-001.wav"))
    }

    func testScanOrdersChunksAndAddsUpOffsetsPerTrack() async throws {
        let found = try MeetingFolderScan.scan(folder)
        XCTAssertEqual(found.chunks.map { $0.url.lastPathComponent }, ["mic-001.wav", "them-001.wav", "mic-002.wav", "them-002.wav"])
        XCTAssertEqual(found.chunks.map(\.offset), [0, 0, 3, 3])
        XCTAssertEqual(found.appName, "Zoom")
        XCTAssertFalse(found.chunks.contains(where: \.silent))
    }

    func testAppNameFallsBackWhenTheHeaderIsMissing() async {
        XCTAssertEqual(MeetingFolderScan.appName(fromTranscript: nil), "unknown app")
        XCTAssertEqual(MeetingFolderScan.appName(fromTranscript: "no header"), "unknown app")
        XCTAssertEqual(MeetingFolderScan.appName(fromTranscript: "# Meeting 2026-11-14 14:00 (All system audio)\n[x]"), "All system audio")
    }

    // MARK: Compressed recording (#1319)

    /// A made-up meeting that the clean-up compressed: no WAV chunks, an `audio.m4a` that is only a placeholder because the decoder is a fake.
    private func compress() throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where MeetingFolderScan.chunkName(name) != nil {
            try FileManager.default.removeItem(at: file(name))
        }
        try Data("placeholder".utf8).write(to: file("audio.m4a"))
    }

    private nonisolated static func writeSquare(_ name: String, in directory: URL, seconds: Int = 3) throws {
        let samples = (0..<(seconds * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
        try WAV.encode(samples).write(to: directory.appendingPathComponent(name))
    }

    /// S2: a 2-channel decode gives mic and them chunks, and the transcript keeps Me and Them apart.
    func testACompressedCallIsDecodedIntoOneRunOfChunksForEachSide() async throws {
        try compress()
        nonisolated(unsafe) var decodedInto: URL?
        let expected = file("audio.m4a")
        regenerator.decodeAudio = { audio, scratch in
            XCTAssertEqual(audio, expected)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            for name in ["mic-001.wav", "them-001.wav"] { try Self.writeSquare(name, in: scratch) }
            decodedInto = scratch
        }
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertTrue(ok, regenerator.errors.values.joined())
        XCTAssertEqual(NumberedStub.requests, 2, "the transcriber gets the mic chunk and the them chunk")
        let transcript = try XCTUnwrap(read("transcript.md"))
        XCTAssertTrue(transcript.contains("Me: new words 1"), transcript)
        XCTAssertTrue(transcript.contains("Them: new words 2"), transcript)
        XCTAssertTrue(transcript.hasPrefix("# Meeting 2026-11-14 14:00 (Zoom)\n"), "the app comes from the old transcript")
        let scratch = try XCTUnwrap(decodedInto)
        // Removed in the background right after the run.
        for _ in 0..<50 where FileManager.default.fileExists(atPath: scratch.path) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path), "the decoded chunks are removed")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { MeetingFolderScan.chunkName($0) == nil },
                      "no chunk lands in the meeting folder")
    }

    /// The clock times follow the meeting's date when it is inside the folder's minute.
    func testTheClockTimesOfADecodedMeetingFollowTheMeetingsStart() async throws {
        try compress()
        regenerator.decodeAudio = { _, scratch in
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Self.writeSquare("mic-001.wav", in: scratch)
        }
        let minute = try XCTUnwrap(MeetingLibrary.date(folderName: "2026-11-14-1400"))
        let base = try record()
        let exact = MeetingRecord(folder: base.folder, date: minute.addingTimeInterval(42), preview: "", hasSummary: true, hasTranscript: true, hasAudio: true)
        await regenerator.regenerate(exact, mode: .full)
        XCTAssertTrue(try XCTUnwrap(read("transcript.md")).contains("[14:00:42] Me: new words 1"))
    }

    /// S3: a 1-channel decode gives room chunks, and speaker recognition runs for them.
    func testACompressedRoomMeetingKeepsSpeakerRecognition() async throws {
        try compress()
        try "# Meeting 2026-11-14 14:00 (Room)\n[14:00:00] Speaker 1: old\n".write(to: file("transcript.md"), atomically: true, encoding: .utf8)
        regenerator.decodeAudio = { _, scratch in
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Self.writeSquare("room-001.wav", in: scratch)
        }
        let diarizer = CountingDiarizer()
        regenerator.diarizer = diarizer
        regenerator.recogniseSpeakers = { true }
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertTrue(ok, regenerator.errors.values.joined())
        XCTAssertEqual(diarizer.calls, 1, "the room chunk goes to the diarizer")
        XCTAssertEqual(NumberedStub.requests, 1)
    }

    func testACompressedMeetingOfThisDeviceCanBeTranscribedAgain() async throws {
        try compress()
        let other = root.appendingPathComponent("2026-11-14-1500")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("placeholder".utf8).write(to: other.appendingPathComponent("audio.m4a"))
        try oldTranscript.write(to: other.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        let list = MeetingDisk(root: root, database: nil).load(recorders: nil, records: nil, labels: nil,
                                                               elsewhere: { _ in ["2026-11-14-1500"] })
        let here = try XCTUnwrap(list.records.first { $0.id == "2026-11-14-1400" })
        XCTAssertTrue(here.hasAudio)
        XCTAssertNil(regenerator.unavailableReason(for: here, activeFolder: nil))
        let away = try XCTUnwrap(list.records.first { $0.id == "2026-11-14-1500" })
        XCTAssertFalse(away.hasAudio, "a meeting another device recorded stays out")
    }

    func testADecodeThatFailsLeavesTheMeetingAsItWas() async throws {
        try compress()
        struct Broken: Error {}
        regenerator.decodeAudio = { _, _ in throw Broken() }
        let ok = await regenerator.regenerate(try record(), mode: .full)
        XCTAssertFalse(ok)
        XCTAssertEqual(read("transcript.md"), oldTranscript)
        XCTAssertEqual(NumberedStub.requests, 0)
    }
}

/// Counts the chunks it is asked about and gives each one voice.
private final class CountingDiarizer: SpeakerDiarizing, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }

    func diarize(wav: URL) async throws -> ChunkDiarization {
        lock.withLock { count += 1 }
        return try await OneVoice().diarize(wav: wav)
    }
}

/// Lets a test hold a fake summary open while it looks at the regenerator.
private actor AsyncGate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        opened = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

private final class TraceEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var all: [String] { lock.withLock { stored } }
    func add(_ event: String) { lock.withLock { stored.append(event) } }
}
