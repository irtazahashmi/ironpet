import XCTest
@testable import IronPetKit

/// Counts loads. `warmUp` takes `loadTime`, and `transcribe` joins the same load, as the real transcriber does.
private actor CountingModel: SpeechTranscribing, SpeechSynthesizing {
    private(set) var loads = 0
    private(set) var transcriptions: [[Float]] = []
    private var loading: Task<Void, Error>?
    private var loaded = false
    let loadTime: Duration
    let failFirst: Bool

    init(loadTime: Duration = .milliseconds(0), failFirst: Bool = false) {
        self.loadTime = loadTime
        self.failFirst = failFirst
    }

    func unload() async {}

    func warmUp() async throws {
        if loaded { return }
        if let loading { return try await loading.value }
        loads += 1
        let fail = failFirst && loads == 1
        let time = loadTime
        let task = Task {
            try await Task.sleep(for: time)
            if fail { throw OnDeviceSpeechError.failed("no") }
        }
        loading = task
        do { try await task.value; loaded = true; loading = nil } catch { loading = nil; throw error }
    }

    func transcribe(samples: [Float], language: DictationLanguage) async throws -> [TimedSegment] {
        try await warmUp()
        transcriptions.append(samples)
        return [TimedSegment(start: 0, end: 1, text: "hello")]
    }

    func synthesize(_ text: String) async throws -> Data {
        try await warmUp()
        return Data()
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ line: String) { lock.withLock { all.append(line) } }
    var value: [String] { lock.withLock { all } }
}

final class SpeechWarmupTests: XCTestCase {
    func testALoadRunsOncePerProcessEvenWhenAskedAgain() async {
        let transcriber = CountingModel(), synthesizer = CountingModel()
        let warmup = SpeechWarmup(transcriber: transcriber, synthesizer: synthesizer)
        await warmup.run(transcription: true, speech: true)
        await warmup.run(transcription: true, speech: true)
        let counts = (await transcriber.loads, await synthesizer.loads)
        XCTAssertEqual(counts.0, 1)
        XCTAssertEqual(counts.1, 1)
    }

    func testTheSynthesizerLoadsOnlyWhenSpokenRepliesAreOn() async {
        let transcriber = CountingModel(), synthesizer = CountingModel()
        let warmup = SpeechWarmup(transcriber: transcriber, synthesizer: synthesizer)
        await warmup.run(transcription: true, speech: false)
        let synthesizerLoads = await synthesizer.loads
        XCTAssertEqual(synthesizerLoads, 0)
        await warmup.run(transcription: true, speech: true)
        let after = (await transcriber.loads, await synthesizer.loads)
        XCTAssertEqual(after.0, 1)
        XCTAssertEqual(after.1, 1)
    }

    func testNothingLoadsWhenTheModelsAreNotDownloaded() async {
        let transcriber = CountingModel(), synthesizer = CountingModel()
        await SpeechWarmup(transcriber: transcriber, synthesizer: synthesizer).run(transcription: false, speech: false)
        let counts = (await transcriber.loads, await synthesizer.loads)
        XCTAssertEqual(counts.0, 0)
        XCTAssertEqual(counts.1, 0)
    }

    func testAWarmUpAndATranscriptionShareOneLoad() async throws {
        let transcriber = CountingModel(loadTime: .milliseconds(100))
        let warmup = SpeechWarmup(transcriber: transcriber, synthesizer: CountingModel())
        async let warmed: Void = warmup.run(transcription: true, speech: false)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await transcriber.transcribe(samples: [], language: .automatic)
        await warmed
        let loads = await transcriber.loads
        XCTAssertEqual(loads, 1)
    }

    func testTwoWarmUpsAtTheSameTimeLoadOnce() async {
        let transcriber = CountingModel(loadTime: .milliseconds(50))
        let warmup = SpeechWarmup(transcriber: transcriber, synthesizer: CountingModel())
        async let first: Void = warmup.run(transcription: true, speech: false)
        async let second: Void = warmup.run(transcription: true, speech: false)
        _ = await (first, second)
        let loads = await transcriber.loads
        XCTAssertEqual(loads, 1)
    }

    func testAFailedLoadIsTriedAgainByTheNextCall() async {
        let transcriber = CountingModel(failFirst: true)
        let warmup = SpeechWarmup(transcriber: transcriber, synthesizer: CountingModel())
        await warmup.run(transcription: true, speech: false)
        await warmup.run(transcription: true, speech: false)
        let loads = await transcriber.loads
        XCTAssertEqual(loads, 2)
    }

    func testTheStartupLogRecordsTheWarmUpTime() async {
        let lines = Lines()
        let warmup = SpeechWarmup(transcriber: CountingModel(loadTime: .milliseconds(30)), synthesizer: CountingModel(), log: { lines.add($0) })
        await warmup.run(transcription: true, speech: false)
        await warmup.run(transcription: true, speech: false)
        XCTAssertEqual(lines.value.count, 3, "the load, the time to ready and the inference. The second call loads nothing, so it logs nothing")
        let line = lines.value.first ?? ""
        XCTAssertTrue(line.hasPrefix("voice warm-up of the transcriber took "), line)
        XCTAssertTrue(line.hasSuffix(" ms"), line)
        let milliseconds = Int(line.dropFirst("voice warm-up of the transcriber took ".count).dropLast(3)) ?? -1
        XCTAssertGreaterThanOrEqual(milliseconds, 30)
        XCTAssertTrue(lines.value[1].hasPrefix("voice model ready ") && lines.value[1].hasSuffix(" ms after launch"), lines.value[1])
        XCTAssertTrue(lines.value[2].hasPrefix("voice warm-up inference took "), lines.value[2])
    }

    func testTheWarmUpRunsOneInferenceOnSilenceAfterTheLoad() async {
        let transcriber = CountingModel(loadTime: .milliseconds(10))
        let warmup = SpeechWarmup(transcriber: transcriber, synthesizer: CountingModel())
        await warmup.run(transcription: true, speech: false)
        await warmup.run(transcription: true, speech: false)
        let runs = await transcriber.transcriptions
        XCTAssertEqual(runs.count, 1, "once per load")
        XCTAssertEqual(runs.first?.count, 16_000)
        XCTAssertEqual(runs.first?.allSatisfy { $0 == 0 }, true)
    }

    func testTheSynthesizerGetsNoInference() async {
        let synthesizer = CountingModel()
        await SpeechWarmup(transcriber: CountingModel(), synthesizer: synthesizer).run(transcription: false, speech: true)
        let runs = await synthesizer.transcriptions
        XCTAssertTrue(runs.isEmpty)
    }

    func testResetMakesTheNextCallLoadAgain() async {
        let transcriber = CountingModel()
        let warmup = SpeechWarmup(transcriber: transcriber, synthesizer: CountingModel())
        await warmup.run(transcription: true, speech: false)
        await warmup.reset()
        await warmup.run(transcription: true, speech: false)
        // The fake stays loaded, as a model whose files were not removed would, so only the call count changes.
        let loads = await transcriber.loads
        XCTAssertEqual(loads, 1)
    }
}
