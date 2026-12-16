import XCTest
@testable import IronPetCore
@testable import IronPetKit

final class VoiceActivityTests: XCTestCase {
    private let frame: TimeInterval = 0.02

    /// Feeds `seconds` of frames at `level` and returns the events in order.
    private func feed(_ activity: inout VoiceActivity, level: Float, seconds: TimeInterval) -> [VoiceActivity.Event] {
        (0..<Int((seconds / frame).rounded())).compactMap { _ in activity.feed(level: level, duration: frame) }
    }

    func testSpeechStartsAfterTheHoldAndEndsAfterTheHangover() {
        var activity = VoiceActivity()
        XCTAssertEqual(feed(&activity, level: 0.05, seconds: 1), [])
        XCTAssertEqual(feed(&activity, level: 0.6, seconds: 0.1), [], "shorter than the start hold")
        XCTAssertEqual(feed(&activity, level: 0.6, seconds: 1), [.started])
        // A breath between words is not the end.
        XCTAssertEqual(feed(&activity, level: 0.05, seconds: 0.4), [])
        XCTAssertEqual(feed(&activity, level: 0.6, seconds: 0.5), [])
        let events = feed(&activity, level: 0.05, seconds: 0.8)
        guard case .ended(let voiced)? = events.first else { return XCTFail("expected an end, got \(events)") }
        XCTAssertEqual(voiced, 2.0, accuracy: 0.1)
        XCTAssertFalse(activity.isSpeaking)
    }

    func testAClickIsDiscarded() {
        var activity = VoiceActivity()
        XCTAssertEqual(feed(&activity, level: 0.7, seconds: 0.16), [.started])
        XCTAssertEqual(feed(&activity, level: 0.0, seconds: 0.8), [.discarded])
    }

    func testANoisyRoomRaisesTheStartLevel() {
        var activity = VoiceActivity()
        let quiet = activity.startLevel
        _ = feed(&activity, level: 0.3, seconds: 10)
        XCTAssertGreaterThan(activity.startLevel, quiet)
        // The room's own hum never counts as speech.
        XCTAssertFalse(activity.isSpeaking)
        XCTAssertEqual(feed(&activity, level: 0.4, seconds: 1), [], "just above the old threshold is still the room")
        XCTAssertEqual(feed(&activity, level: 0.7, seconds: 0.2), [.started])
    }

    func testDuringPlaybackOnlyLouderLongerSpeechInterrupts() {
        var activity = VoiceActivity()
        activity.playback = true
        // The pet's own voice leaking through echo cancellation.
        XCTAssertEqual(feed(&activity, level: 0.45, seconds: 2), [])
        XCTAssertEqual(feed(&activity, level: 0.7, seconds: 0.2), [], "shorter than the barge-in hold")
        _ = feed(&activity, level: 0.1, seconds: 0.1)
        XCTAssertEqual(feed(&activity, level: 0.7, seconds: 0.3), [.started])
    }

    func testACoughOrADoorDuringPlaybackDoesNotInterrupt() {
        var activity = VoiceActivity()
        activity.playback = true
        // Loud, but shorter than the hold, with quiet between: the hold restarts each time.
        for _ in 0..<5 {
            XCTAssertEqual(feed(&activity, level: 0.9, seconds: 0.2), [])
            XCTAssertEqual(feed(&activity, level: 0.1, seconds: 0.3), [])
        }
        XCTAssertFalse(activity.isSpeaking)
    }

    func testThePetsOwnVoiceNeverStartsAnUtteranceEvenAtItsLoudestResidue() {
        var activity = VoiceActivity()
        activity.playback = true
        XCTAssertEqual(feed(&activity, level: activity.tuning.bargeInLevel - 0.01, seconds: 60), [])
    }

    func testBargeInStartsWithinHalfASecondOfTheFirstVoicedFrame() {
        var activity = VoiceActivity()
        activity.playback = true
        var elapsed: TimeInterval = 0
        var started = false
        while !started, elapsed < 2 {
            started = activity.feed(level: 0.8, duration: frame) == .started
            elapsed += frame
        }
        XCTAssertTrue(started)
        XCTAssertLessThan(elapsed, 0.5)
    }

    func testTheFirstWordsOfABargeInAreInTheUtterance() {
        var cutter = UtteranceCutter()
        cutter.activity.playback = true
        let samplesPerFrame = Int(Double(WAV.sampleRate) * frame)
        func feed(_ level: Float, seconds: TimeInterval) -> [UtteranceCutter.Cut] {
            (0..<Int((seconds / frame).rounded())).compactMap { _ in
                cutter.feed([Int16](repeating: level > 0.3 ? 8_000 : 10, count: samplesPerFrame), level: level)
            }
        }
        XCTAssertEqual(feed(0.2, seconds: 1), [])
        XCTAssertEqual(feed(0.8, seconds: 0.5), [.started])
        guard case .finished(let wav)? = feed(0.05, seconds: 1).last else { return XCTFail("expected the utterance to end") }
        // The detector needs the hold to be sure, and the lead-in must cover it, so the voiced audio is whole.
        XCTAssertLessThan(cutter.activity.tuning.bargeInHold, UtteranceCutter.leadIn)
        let voiced = stride(from: 44, to: wav.count - 1, by: 2).filter { Int16(littleEndian: Int16(wav[$0]) | Int16(wav[$0 + 1]) << 8) == 8_000 }.count
        XCTAssertEqual(Double(voiced) / Double(WAV.sampleRate), 0.5, accuracy: 0.03, "the voiced half second is all there")
    }

    func testALongUtteranceIsCutAtTheLimit() {
        var activity = VoiceActivity()
        activity.tuning.maxUtterance = 2
        let events = feed(&activity, level: 0.6, seconds: 3)
        XCTAssertEqual(events.first, .started)
        guard case .ended? = events.dropFirst().first else { return XCTFail("expected a cut, got \(events)") }
    }

    func testTheCutterKeepsTheLeadInAndReturnsTheUtterance() throws {
        var cutter = UtteranceCutter()
        let samplesPerFrame = Int(Double(WAV.sampleRate) * frame)
        func feed(_ level: Float, seconds: TimeInterval) -> [UtteranceCutter.Cut] {
            (0..<Int((seconds / frame).rounded())).compactMap { _ in
                cutter.feed([Int16](repeating: level > 0.3 ? 8_000 : 10, count: samplesPerFrame), level: level)
            }
        }
        XCTAssertEqual(feed(0.05, seconds: 1), [])
        XCTAssertEqual(feed(0.6, seconds: 1), [.started])
        let cuts = feed(0.05, seconds: 0.8)
        guard case .finished(let wav)? = cuts.first else { return XCTFail("expected a WAV, got \(cuts)") }
        let duration = try XCTUnwrap(WAV.duration(of: wav))
        // One second of speech, the lead-in before the start was certain, and the closing pause.
        XCTAssertEqual(duration, 1 + UtteranceCutter.leadIn - 0.12 + 0.12 + 0.7, accuracy: 0.15)
        XCTAssertEqual(feed(0.05, seconds: 1), [])
    }

    // MARK: Far field wake word

    /// The level for a dB value on the level scale: -50 dB is 0, 0 dB is 1.
    private func level(db: Float) -> Float { max(0, min(1, (db + 50) / 50)) }

    func testFarFieldSpeechStartsWithTheWakeWordTuning() {
        var activity = VoiceActivity(tuning: .wakeWord)
        XCTAssertEqual(feed(&activity, level: level(db: -55), seconds: 3), [])
        XCTAssertEqual(feed(&activity, level: level(db: -40), seconds: 0.5), [.started])
    }

    func testFarFieldSpeechIsMissedWithTheConversationTuning() {
        var activity = VoiceActivity()
        XCTAssertEqual(feed(&activity, level: level(db: -55), seconds: 3), [])
        XCTAssertEqual(feed(&activity, level: level(db: -40), seconds: 0.5), [])
    }

    func testAFanDoesNotStartTheWakeWordInAMinute() {
        var activity = VoiceActivity(tuning: .wakeWord)
        var events: [VoiceActivity.Event] = []
        for frameIndex in 0..<3000 {
            let jitter = Float(frameIndex % 5) - 2  // -1...+1 dB around -45 dB
            events += feed(&activity, level: level(db: -45 + jitter * 0.5), seconds: frame)
        }
        XCTAssertEqual(events, [])
        XCTAssertFalse(activity.isSpeaking)
    }

    func testCloseMicLevelsBehaveTheSameWithEitherTuning() {
        func run(_ tuning: VoiceActivity.Tuning) -> [VoiceActivity.Event] {
            var activity = VoiceActivity(tuning: tuning)
            var events = feed(&activity, level: level(db: -50), seconds: 2)
            events += feed(&activity, level: level(db: -20), seconds: 1)
            events += feed(&activity, level: level(db: -50), seconds: 1)
            return events
        }
        XCTAssertEqual(run(.wakeWord), run(VoiceActivity.Tuning()))
        XCTAssertEqual(run(VoiceActivity.Tuning()).first, .started)
    }

    func testASoundUnderTheThresholdIsReportedAsANearMiss() {
        var activity = VoiceActivity(tuning: .wakeWord)
        _ = feed(&activity, level: level(db: -55), seconds: 2)
        _ = feed(&activity, level: level(db: -46), seconds: 0.3)
        XCTAssertNil(activity.takeNearMiss(), "still going")
        _ = feed(&activity, level: level(db: -55), seconds: 0.3)
        let miss = activity.takeNearMiss()
        XCTAssertEqual(miss?.peak ?? 0, level(db: -46), accuracy: 0.001)
        XCTAssertNil(activity.takeNearMiss(), "reading clears it")
    }

    func testResettingTheNoiseFloorForgetsAnOldRoom() {
        var activity = VoiceActivity(tuning: .wakeWord)
        _ = feed(&activity, level: 0.13, seconds: 60)
        XCTAssertGreaterThan(activity.noiseFloor, 0.12)
        activity.resetNoiseFloor()
        XCTAssertEqual(activity.noiseFloor, 0.1, accuracy: 0.0001)
    }

    func testAHotMicrophoneStillReachesTheStartThreshold() {
        for tuning in [VoiceActivity.Tuning.wakeWord, VoiceActivity.Tuning()] {
            var activity = VoiceActivity(tuning: tuning)
            // Room sound near -6 dB with peaks at 0 dB, as on a USB microphone at input volume 100.
            // The room gets louder slowly, so the floor follows it up instead of the room counting as speech.
            for frameIndex in 0..<9000 {
                let room = min(level(db: -6.5), 0.05 + Float(frameIndex) * 0.0001)
                _ = activity.feed(level: frameIndex % 10 == 0 ? level(db: -1) : room, duration: frame)
            }
            XCTAssertFalse(activity.isSpeaking)
            XCTAssertLessThanOrEqual(activity.startLevel, tuning.maxStartLevel)
            XCTAssertLessThan(activity.startLevel, 1)
            _ = activity.takeNearMiss()
            XCTAssertEqual(feed(&activity, level: 1, seconds: 0.3), [.started])
        }
    }

    func testACappedThresholdIsReportedEveryFewSeconds() {
        var activity = VoiceActivity(tuning: .wakeWord)
        for frameIndex in 0..<9000 {
            let room = min(level(db: -6.5), 0.05 + Float(frameIndex) * 0.0001)
            _ = activity.feed(level: room, duration: frame)
            if let miss = activity.takeNearMiss(), miss.capped {
                XCTAssertEqual(miss.startLevel, VoiceActivity.Tuning.wakeWord.maxStartLevel, accuracy: 0.0001)
                XCTAssertGreaterThan(miss.noiseFloor, 0.7)
                return
            }
        }
        XCTFail("a capped threshold was never reported")
    }

    func testAQuietRoomNeverReportsACappedThreshold() {
        var activity = VoiceActivity(tuning: .wakeWord)
        for _ in 0..<2000 {
            _ = activity.feed(level: level(db: -45), duration: frame)
            XCTAssertFalse(activity.takeNearMiss()?.capped ?? false)
        }
    }

    func testAQuietBuiltInMicrophoneFloorStillTriggers() {
        var activity = VoiceActivity(tuning: .wakeWord)
        _ = feed(&activity, level: level(db: -52), seconds: 5)
        XCTAssertEqual(activity.startLevel, VoiceActivity.Tuning.wakeWord.minStartLevel, accuracy: 0.0001)
        XCTAssertEqual(feed(&activity, level: level(db: -40), seconds: 0.5), [.started])
    }

    // MARK: Steady room noise (#1003)

    /// A seeded generator, so a failure reproduces.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 11 ^ state << 7
        }
    }

    /// Room noise at `db` with +-2 dB of jitter, a phrase `over` dB above it in 0.25 s words with 0.08 s gaps.
    private struct Room {
        var rng = Seeded(state: 1003)
        func noise(_ db: Float, _ rng: inout Seeded) -> Float { level(db + Float.random(in: -2...2, using: &rng)) }
        func level(_ db: Float) -> Float { max(0, min(1, (db + 50) / 50)) }
    }

    private struct Run {
        var activity: VoiceActivity
        var room = Room()
        var rng = Seeded(state: 1003)
        var events: [(at: TimeInterval, event: VoiceActivity.Event)] = []
        var clock: TimeInterval = 0
        let frame: TimeInterval = 0.02

        init(tuning: VoiceActivity.Tuning = .wakeWord) { activity = VoiceActivity(tuning: tuning) }

        mutating func noise(db: Float, seconds: TimeInterval) {
            for _ in 0..<Int((seconds / frame).rounded()) { step(room.noise(db, &rng)) }
        }

        /// Words with short gaps, each frame `over` dB above `roomDB` with its own jitter.
        mutating func phrase(over: Float, roomDB: Float, seconds: TimeInterval) {
            let frames = Int((seconds / frame).rounded())
            for index in 0..<frames {
                let inGap = index % 17 >= 13  // 0.08 s gap after each 0.26 s word
                let speech = roomDB + over + Float.random(in: -4...4, using: &rng)
                step(inGap ? room.noise(roomDB, &rng) : max(room.level(speech), room.noise(roomDB, &rng)))
            }
        }

        mutating func step(_ level: Float) {
            clock += frame
            if let event = activity.feed(level: level, duration: frame) { events.append((clock, event)) }
        }

        var ends: [(at: TimeInterval, voiced: TimeInterval)] {
            events.compactMap { if case .ended(let voiced) = $0.event { return ($0.at, voiced) } else { return nil } }
        }
    }

    private func assertOneUtterance(room: Float, over: Float, floorKnown: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        var run = Run()
        run.noise(db: room, seconds: floorKnown ? 20 : 0.5)
        let before = run.ends.count
        XCTAssertFalse(run.activity.isSpeaking, "the floor is learned before the phrase", file: file, line: line)
        run.phrase(over: over, roomDB: room, seconds: 1.8)
        let lastWord = run.clock
        run.noise(db: room, seconds: 3)
        let ends = Array(run.ends.dropFirst(before))
        XCTAssertEqual(ends.count, 1, "room \(room) dB, phrase +\(over) dB: \(run.events)", file: file, line: line)
        guard let end = ends.first else { return }
        XCTAssertLessThan(end.at - lastWord, 1.1, "ends about a second after the last word, room \(room) dB", file: file, line: line)
        XCTAssertTrue((0.4...15).contains(end.voiced), "within the listener's limits: \(end.voiced) s", file: file, line: line)
        XCTAssertFalse(run.activity.isSpeaking, file: file, line: line)
    }

    func testThePhraseEndsAboutASecondAfterTheLastWordInSteadyNoise() {
        for room: Float in [-55, -52, -48, -45, -42, -38, -34, -30] {
            assertOneUtterance(room: room, over: max(10, -25 - room))
        }
        assertOneUtterance(room: -42, over: 17)  // the issue: room -42 dB, phrase -25 dB
        assertOneUtterance(room: -52, over: 17)  // the issue: room -52 dB, phrase -35 dB
    }

    func testAMicrophoneOpenedInANoisyRoomLeavesSpeechAndHearsThePhrase() {
        var run = Run()
        run.noise(db: -32, seconds: 12)  // the floor starts at -45 dB and was never learned
        XCTAssertFalse(run.activity.isSpeaking, "stuck in speech: \(run.events)")
        XCTAssertLessThan(run.ends.last?.voiced ?? 0, 8, "the false start ends within a few seconds")
        let before = run.ends.count
        run.phrase(over: 12, roomDB: -32, seconds: 1.8)
        run.noise(db: -32, seconds: 3)
        XCTAssertEqual(run.ends.count - before, 1)
        XCTAssertFalse(run.activity.isSpeaking)
    }

    func testARoomThatGetsLouderDuringSpeechReturnsToListening() {
        var run = Run()
        run.noise(db: -50, seconds: 20)
        run.phrase(over: 15, roomDB: -50, seconds: 1)
        let fanStarts = run.clock
        run.noise(db: -30, seconds: 10)  // a fan starts and stays on
        XCTAssertFalse(run.activity.isSpeaking, "stuck in speech: \(run.events)")
        XCTAssertLessThan((run.ends.last?.at ?? 99) - fanStarts, 6)
        let before = run.ends.count
        run.phrase(over: 12, roomDB: -30, seconds: 1.8)
        run.noise(db: -30, seconds: 3)
        XCTAssertEqual(run.ends.count - before, 1)
    }

    func testAPhraseAfterOtherTalkingStillEndsOnItsOwnPause() {
        var run = Run()
        run.noise(db: -45, seconds: 20)
        run.phrase(over: 14, roomDB: -45, seconds: 6)
        run.noise(db: -45, seconds: 0.3)  // a breath, shorter than the hangover
        run.phrase(over: 20, roomDB: -45, seconds: 1.5)
        run.noise(db: -45, seconds: 3)
        XCTAssertEqual(run.ends.count, 1)
        XCTAssertEqual(run.ends.first?.voiced ?? 0, 7.8, accuracy: 0.6, "one utterance, ending only after the phrase")
    }

    func testTheConversationAndDesktopTuningsKeepTheirValues() {
        let normal = VoiceActivity.Tuning()
        XCTAssertNil(normal.pauseAboveFloor)
        XCTAssertEqual(normal.endDrop, 0.08)
        XCTAssertEqual(normal.startMargin, 0.18)
        XCTAssertEqual(normal.minStartLevel, 0.36)
        XCTAssertEqual(VoiceActivity.Tuning.wakeWord.startMargin, 0.06)
        XCTAssertEqual(VoiceActivity.Tuning.wakeWord.minStartLevel, 0.14)
    }
}
