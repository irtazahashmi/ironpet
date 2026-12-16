import XCTest
@testable import IronPetKit

/// Hears one sentence and records the prompt it was given.
private final class PromptRecordingTranscriber: SpeechTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String?] = []
    let text: String
    init(_ text: String) { self.text = text }

    var received: [String?] { lock.withLock { prompts } }

    func transcribe(samples: [Float]) async throws -> [TimedSegment] { try await transcribe(samples: samples, prompt: nil) }

    func transcribe(samples: [Float], prompt: String?) async throws -> [TimedSegment] {
        lock.withLock { prompts.append(prompt) }
        return [TimedSegment(start: 1, end: 9, text: text)]
    }
}

/// S1: a term that synced to the phone is in the prompt and the correction of dictation, voice mode and a meeting, through the rules the
/// Mac uses too (`VocabularyRules`).
final class PhoneVocabularyTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("phone-vocab-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func list(_ name: String = "phone") -> PhoneWordList {
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return PhoneWordList(database: StandaloneDatabase(directory: folder))
    }

    private func collectTranscript(_ channel: LocalVoiceChannel) async throws -> String {
        for try await item in channel.incoming() {
            if case .text(let text) = item, case .transcript(_, let spoken)? = VoiceServerMessage.parse(text) { return spoken }
        }
        return ""
    }

    private func dictate(_ channel: LocalVoiceChannel, mode: VoiceMode) async throws -> String {
        let transcript = Task { try await collectTranscript(channel) }
        try await channel.send(text: VoiceClientMessage.start(id: "v", mode: mode).json)
        var framer = VoiceFramer()
        for frame in framer.append(AudioFixture.pcm(seconds: 1)) { try await channel.send(binary: frame) }
        if let last = framer.flush() { try await channel.send(binary: last) }
        try await channel.send(text: VoiceClientMessage.end(id: "v").json)
        return try await transcript.value
    }

    func testThePromptAndTheCorrectionComeFromTheList() async throws {
        let words = list()
        words.add("Langfuse", misheard: ["length fuse"])
        words.add("Kubernetes")
        let vocabulary = SpokenVocabulary(wordList: words)
        XCTAssertEqual(vocabulary.prompt(), "Langfuse, Kubernetes")
        let corrected = await vocabulary.correct("we trace it in length fuse")
        XCTAssertEqual(corrected, "we trace it in Langfuse")
        XCTAssertNil(SpokenVocabulary.none.prompt())
        let untouched = await SpokenVocabulary.none.correct("we trace it in length fuse")
        XCTAssertEqual(untouched, "we trace it in length fuse")
    }

    func testMemoryNamesCountLikeOnTheMac() async throws {
        let words = list()
        words.add("Langfuse")
        let vocabulary = SpokenVocabulary(wordList: words, entityNames: { ["Al", "Mochi Labs", "langfuse"] })
        XCTAssertEqual(vocabulary.prompt(), "Langfuse, Mochi Labs", "a short name and a repeat of a list term are left out")
        XCTAssertEqual(vocabulary.terms(), VocabularyRules.knownTerms(words: words.terms, names: ["Al", "Mochi Labs", "langfuse"]),
                       "the phone builds its terms with the Mac's rules")
    }

    func testAChangeToTheListCountsFromTheNextCall() async throws {
        let words = list()
        let vocabulary = SpokenVocabulary(wordList: words)
        XCTAssertNil(vocabulary.prompt())
        words.add("Langfuse")
        XCTAssertEqual(vocabulary.prompt(), "Langfuse")
        words.remove(id: "langfuse")
        XCTAssertNil(vocabulary.prompt())
    }

    func testDictationAndVoiceModeHandTheModelThePromptAndCorrectTheText() async throws {
        let words = list()
        words.add("Langfuse", misheard: ["length fuse"])
        for mode in [VoiceMode.draft, .send] {
            let transcriber = PromptRecordingTranscriber("check length fuse")
            let channel = LocalVoiceChannel(transcriber: transcriber, synthesizer: nil, vocabulary: SpokenVocabulary(wordList: words), respond: { _ in "" })
            let text = try await dictate(channel, mode: mode)
            XCTAssertEqual(text, "check Langfuse", "\(mode)")
            XCTAssertEqual(transcriber.received, ["Langfuse"], "\(mode)")
        }
    }

    func testWithoutAVocabularyNothingChanges() async throws {
        let transcriber = PromptRecordingTranscriber("check length fuse")
        let channel = LocalVoiceChannel(transcriber: transcriber, synthesizer: nil, respond: { _ in "" })
        let text = try await dictate(channel, mode: .draft)
        XCTAssertEqual(text, "check length fuse")
        XCTAssertEqual(transcriber.received, [nil])
    }

    func testAMeetingChunkGetsThePromptAndEachSegmentIsCorrected() async throws {
        let words = list("meeting-terms")
        words.add("Langfuse", misheard: ["length fuse"])
        let folder = directory.appendingPathComponent("meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = LocalMeetingStore(database: StandaloneDatabase(directory: folder))
        let transcriber = PromptRecordingTranscriber("We ship length fuse on Friday.")
        let processor = LocalMeetingProcessor(directory: folder.appendingPathComponent("work"), meetings: store, transcriber: transcriber, diarizer: nil,
                                              makeSummarizer: { nil }, vocabulary: SpokenVocabulary(wordList: words))
        let queue = MeetingRecordingQueue(folder: folder.appendingPathComponent("queue"))
        let recording = try queue.begin()
        _ = try queue.append(recording.id, wav: AudioFixture.wav(seconds: 30))
        queue.stop(recording.id)
        _ = await queue.drain(using: processor)
        XCTAssertEqual(transcriber.received, ["Langfuse"])
        XCTAssertEqual(try XCTUnwrap(store.meetings().first).lines.map(\.text), ["We ship Langfuse on Friday."])
    }

    func testASlowCorrectorIsCutOffAtTheBudget() async {
        let vocabulary = SpokenVocabulary(budget: 0.1, corrector: { text, _ in try await Task.sleep(for: .seconds(5)); return text.uppercased() },
                                          terms: { [KnownTerm(spelling: "Langfuse")] })
        let started = Date()
        let text = await vocabulary.correct("open length fuse")
        XCTAssertEqual(text, "open length fuse")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }
}
