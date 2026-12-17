import XCTest
@testable import IronPetCore

/// Answers with scripted confidences, one entry per call, and counts the calls.
final class FakeSoundClassifier: DesktopSoundClassifying, @unchecked Sendable {
    private let lock = NSLock()
    private var scripted: [[String: Double]]
    private let fallback: [String: Double]
    private(set) var windows: [[Float]] = []

    init(_ scripted: [[String: Double]] = [], fallback: [String: Double] = [DesktopSoundTriggers.snapClass: 0.95]) {
        self.scripted = scripted
        self.fallback = fallback
    }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return windows.count }

    func classify(_ samples: [Float], sampleRate: Double) async -> [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        windows.append(samples)
        return scripted.isEmpty ? fallback : scripted.removeFirst()
    }
}

/// Audio built at run time: a quiet room, with short broadband bursts at the given seconds.
enum SoundFixture {
    static let rate = DesktopSoundGate.sampleRate

    static func room(seconds: Double, level: Float = 0.002) -> [Float] {
        var state: UInt32 = 12_345
        return (0..<Int(seconds * Double(rate))).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 24) - 0.5) * 2 * level
        }
    }

    /// A 3 ms burst with a fast decay.
    static func addBurst(_ samples: inout [Float], at seconds: Double, peak: Float = 0.5) {
        var state: UInt32 = 777
        let start = Int(seconds * Double(rate))
        for index in 0..<Int(0.02 * Double(rate)) where start + index < samples.count {
            state = state &* 1_664_525 &+ 1_013_904_223
            let noise = (Float(state >> 8) / Float(1 << 24) - 0.5) * 2
            samples[start + index] += noise * peak * Float(exp(-Double(index) / (0.003 * Double(rate))))
        }
    }

    static func bursts(_ times: [Double], seconds: Double, peak: Float = 0.5) -> [Float] {
        var samples = room(seconds: seconds)
        for time in times { addBurst(&samples, at: time, peak: peak) }
        return samples
    }
}

@MainActor
final class DesktopSoundTriggerTests: XCTestCase {
    var clock = Date(timeIntervalSince1970: 2_000_000)
    var events: [DesktopTriggerEvent] = []
    var logs: [String] = []
    var rules: Set<DesktopTrigger> = []
    var active = true
    var echo = DesktopEchoGuard()
    var ownSound = DesktopOwnSound()

    private func make(_ classifier: DesktopSoundClassifying) -> DesktopSoundTriggers {
        let sounds = DesktopSoundTriggers(classifier: classifier)
        sounds.now = { [unowned self] in clock }
        sounds.isActive = { [unowned self] in active }
        sounds.hasRule = { [unowned self] in rules.contains($0) }
        sounds.emit = { [unowned self] in events.append($0) }
        sounds.log = { [unowned self] in logs.append($0) }
        sounds.echo = echo
        sounds.ownSound = ownSound
        return sounds
    }

    /// Feeds the audio in 100 ms chunks, moving the clock with it, and waits for each classification.
    private func play(_ samples: [Float], into sounds: DesktopSoundTriggers) async {
        let chunk = 1_600
        for offset in stride(from: 0, to: samples.count, by: chunk) {
            clock = clock.addingTimeInterval(0.1)
            sounds.feed(Array(samples[offset..<min(offset + chunk, samples.count)]))
            await sounds.settle()
        }
    }

    // MARK: The gate

    func testTheGateFindsAShortLoudPeakAndHandsOverHalfASecond() async {
        var gate = DesktopSoundGate()
        var hits = gate.feed(SoundFixture.bursts([1.0], seconds: 2), now: clock)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.window.count, 8_000)
        hits = gate.feed(SoundFixture.room(seconds: 1), now: clock)
        XCTAssertTrue(hits.isEmpty)
    }

    func testTheGateIgnoresQuietClicksSpeechLikeTonesAndAHeldNote() async {
        var gate = DesktopSoundGate()
        XCTAssertTrue(gate.feed(SoundFixture.bursts([1.0], seconds: 2, peak: 0.05), now: clock).isEmpty, "under 0.1 of full scale")
        gate.reset()
        var held = SoundFixture.room(seconds: 3)
        for index in 16_000..<40_000 { held[index] += 0.4 * Float(sin(Double(index) * 0.2)) }
        XCTAssertTrue(gate.feed(held, now: clock).isEmpty, "a note that does not fall back is not a short sound")
    }

    func testTheBufferIsCappedAtOneAndAHalfSeconds() async {
        var gate = DesktopSoundGate()
        _ = gate.feed(SoundFixture.room(seconds: 10), now: clock)
        XCTAssertEqual(gate.bufferedCount, DesktopSoundGate.capacity)
        XCTAssertEqual(DesktopSoundGate.capacity, Int(1.5 * Double(DesktopSoundGate.sampleRate)))
        gate.reset()
        XCTAssertEqual(gate.bufferedCount, 0)
    }

    // MARK: S1, S3

    func testS1ASnapFiresTheSnapRule() async {
        rules = [.snap]
        let classifier = FakeSoundClassifier()
        let sounds = make(classifier)
        await play(SoundFixture.bursts([1.0], seconds: 2.5), into: sounds)
        XCTAssertEqual(events.map(\.trigger), [.snap])
        XCTAssertEqual(classifier.calls, 1)
        XCTAssertEqual(classifier.windows.first?.count, 8_000)
    }

    func testS3AClapFiresTheClapRuleAndASnapDoesNot() async {
        rules = [.clap]
        let sounds = make(FakeSoundClassifier([[DesktopSoundTriggers.clapClass: 0.9], [DesktopSoundTriggers.snapClass: 0.95]]))
        await play(SoundFixture.bursts([1.0, 2.0], seconds: 3.5), into: sounds)
        XCTAssertEqual(events.map(\.trigger), [.clap], "the clap fired, the snap found no snap rule")
    }

    func testAnUncertainSoundFiresNothing() async {
        rules = [.snap, .clap]
        let sounds = make(FakeSoundClassifier(fallback: [DesktopSoundTriggers.snapClass: 0.5, DesktopSoundTriggers.clapClass: 0.4]))
        await play(SoundFixture.bursts([1.0], seconds: 2.5), into: sounds)
        XCTAssertTrue(events.isEmpty)
    }

    // MARK: S2

    func testS2TwoSnapsApartAreOneDoubleSnapAndNoSnap() async {
        rules = [.snap, .doubleSnap]
        let sounds = make(FakeSoundClassifier())
        await play(SoundFixture.bursts([1.0, 1.4], seconds: 4), into: sounds)
        XCTAssertEqual(events.map(\.trigger), [.doubleSnap])
    }

    func testS2TheEdgesOfTheDoubleSnapRange() async {
        rules = [.doubleSnap]
        for gap in [0.16, 0.68] {
            events = []
            let sounds = make(FakeSoundClassifier())
            await play(SoundFixture.bursts([1.0, 1.0 + gap], seconds: 4), into: sounds)
            XCTAssertEqual(events.map(\.trigger), [.doubleSnap], "gap \(gap)")
        }
    }

    func testS2OnlyASnapRuleFiresAtOnce() async {
        rules = [.snap]
        let sounds = make(FakeSoundClassifier())
        await play(SoundFixture.bursts([1.0], seconds: 1.8), into: sounds)
        XCTAssertEqual(events.map(\.trigger), [.snap], "no wait for a second snap")
    }

    func testS2WithBothRulesASingleSnapWaitsForTheSecondOne() async {
        rules = [.snap, .doubleSnap]
        let sounds = make(FakeSoundClassifier())
        await play(SoundFixture.bursts([1.0], seconds: 1.7), into: sounds)
        XCTAssertTrue(events.isEmpty, "0.7 s have not passed yet")
        await play(SoundFixture.room(seconds: 1.5), into: sounds)
        XCTAssertEqual(events.map(\.trigger), [.snap])
        XCTAssertEqual(events.count, 1)
    }

    func testS2TwoSnapsFarApartAreTwoSnaps() async {
        rules = [.snap, .doubleSnap]
        let sounds = make(FakeSoundClassifier())
        await play(SoundFixture.bursts([1.0, 2.5], seconds: 5), into: sounds)
        XCTAssertEqual(events.map(\.trigger), [.snap, .snap])
    }

    func testS2ADoubleSnapRuleAloneIgnoresASingleSnap() async {
        rules = [.doubleSnap]
        let sounds = make(FakeSoundClassifier())
        await play(SoundFixture.bursts([1.0], seconds: 4), into: sounds)
        XCTAssertTrue(events.isEmpty)
    }

    // MARK: S4

    func testS4WhilePetSpeaksNoRuleFiresAndOneLineSaysWhy() async {
        rules = [.snap]
        let classifier = FakeSoundClassifier()
        let sounds = make(classifier)
        echo.began("hello there", at: clock)
        await play(SoundFixture.bursts([1.0], seconds: 2.5), into: sounds)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(classifier.calls, 0, "the pet's own sound is not even classified")
        XCTAssertEqual(logs.count, 1)
        XCTAssertTrue(logs[0].contains("own voice or sound"), logs[0])
    }

    func testS4TheTwoSecondTailAfterAVoiceLineStillCounts() async {
        rules = [.snap]
        let sounds = make(FakeSoundClassifier())
        let id = echo.began("hello", at: clock)
        echo.ended([id], at: clock.addingTimeInterval(0.5))
        await play(SoundFixture.bursts([1.0], seconds: 2.5), into: sounds)
        XCTAssertTrue(events.isEmpty, "the snap came 1.5 s after the line ended")
    }

    func testS4ASystemSoundLessThanASecondAgoCountsAndAnOlderOneDoesNot() async {
        rules = [.snap]
        let sounds = make(FakeSoundClassifier())
        ownSound.played(at: clock.addingTimeInterval(0.8))
        await play(SoundFixture.bursts([1.0], seconds: 2.5), into: sounds)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(logs.count, 1)
        ownSound = DesktopOwnSound()
        sounds.ownSound = ownSound
        ownSound.played(at: clock.addingTimeInterval(-3))
        sounds.reset()
        logs = []
        await play(SoundFixture.bursts([1.0], seconds: 2.5), into: sounds)
        XCTAssertEqual(events.map(\.trigger), [.snap])
    }

    // MARK: S8

    func testS8NothingReachesTheGateOrTheClassifierWhileInactive() async {
        rules = [.snap]
        active = false
        let classifier = FakeSoundClassifier()
        let sounds = make(classifier)
        await play(SoundFixture.bursts([1.0], seconds: 2.5), into: sounds)
        XCTAssertEqual(sounds.bufferedCount, 0)
        XCTAssertEqual(classifier.calls, 0)
        XCTAssertTrue(events.isEmpty)
    }

    func testS8TheBufferIsEmptiedWhenTheModeTurnsOff() async {
        rules = [.snap]
        let sounds = make(FakeSoundClassifier())
        await play(SoundFixture.room(seconds: 1), into: sounds)
        XCTAssertGreaterThan(sounds.bufferedCount, 0)
        sounds.reset()
        XCTAssertEqual(sounds.bufferedCount, 0)
        await play(SoundFixture.room(seconds: 1), into: sounds)
        active = false
        sounds.feed(SoundFixture.room(seconds: 0.1))
        XCTAssertEqual(sounds.bufferedCount, 0, "the first chunk after the rules go empties it too")
    }

    func testS8TheStoreKnowsWhenASoundRuleIsEnabled() async {
        let store = DesktopTriggerRules(file: nil)
        XCTAssertFalse(store.hasEnabledSound)
        store.save(DesktopTriggerRule(trigger: .phrase("go"), action: .key("cmd+s"), app: nil, appName: "any app", lasts: .session, sends: false))
        XCTAssertFalse(store.hasEnabledSound, "a phrase needs no microphone sound")
        let clap = DesktopTriggerRule(trigger: .clap, action: .key("cmd+s"), app: nil, appName: "any app", lasts: .session, sends: false)
        store.save(clap)
        XCTAssertTrue(store.hasEnabledSound)
        store.setEnabled(id: clap.id, false)
        XCTAssertFalse(store.hasEnabledSound)
    }

    // MARK: S9

    /// The sound code never writes a file, opens a connection or reads a file. The debug entry that reads a WAV is in the controller.
    func testS9TheSoundFilesNeverTouchTheDiskOrTheNetwork() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = ["Sources/IronPetCore/Desktop/Agent/DesktopSoundGate.swift", "Sources/IronPetCore/Desktop/Agent/DesktopSoundTriggers.swift",
                     "Sources/IronPet/Desktop/LiveSoundClassifier.swift", "Sources/IronPet/Desktop/OwnSound.swift"]
        let banned = ["FileManager", "write(to:", "URLSession", "Data(contentsOf:", "String(contentsOf", "NSLog(", "print("]
        for file in files {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for word in banned { XCTAssertFalse(text.contains(word), "\(file) uses \(word)") }
        }
    }
}

/// The agent's side: a sound event goes through the same gate as a phrase.
@MainActor
final class DesktopSoundAgentTests: XCTestCase {
    var screen: TriggerScreen!
    var agent: DesktopAgent!
    var store: DesktopTriggerRules!
    var clock = Date(timeIntervalSince1970: 3_000_000)
    var provider: FakeProvider?

    override func setUp() async throws {
        try await super.setUp()
        screen = TriggerScreen()
        agent = DesktopAgent(screen: screen)
        store = DesktopTriggerRules(file: nil)
        agent.triggers = store
        agent.modeOn = { true }
        agent.requestFromUser = true
        agent.now = { [unowned self] in clock }
        agent.sleeper = { [unowned self] seconds in clock = clock.addingTimeInterval(seconds) }
        agent.makeProvider = { [unowned self] in provider }
    }

    private func soundRule(_ trigger: DesktopTrigger, sends: Bool = false, app: String? = nil) -> DesktopTriggerRule {
        DesktopTriggerRule(trigger: trigger, action: .press(sends ? "Send" : "Next"), app: app, appName: app == nil ? "any app" : "Mail",
                           lasts: .session, sends: sends)
    }

    func testS1ASnapRuleForMailPressesInMail() async {
        store.save(soundRule(.snap, sends: false, app: "com.apple.mail"))
        let task = agent.startTrigger(DesktopTriggerEvent(.snap, at: clock))
        let result = await task?.value
        XCTAssertEqual(result?.kind, .done)
        XCTAssertEqual(screen.performed.map(\.name), ["press"])
    }

    func testS5AQuestionThatIsOpenIsNotAnsweredByASnap() async {
        store.save(soundRule(.snap))
        store.save(DesktopTriggerRule(trigger: .phrase("ship it"), action: .press("Next"), app: nil, appName: "any app", lasts: .session, sends: false))
        var outcome: Task<DesktopAgentResult, Never>?
        var answered: Bool?
        agent.confirm = { [unowned self] _ in
            XCTAssertEqual(agent.state, .confirming)
            outcome = agent.startTrigger(DesktopTriggerEvent(.snap, at: clock))
            answered = false
            return false
        }
        provider = FakeProvider([[DesktopToolCall(name: "trigger_rule", args: ["op": "save", "trigger": ["kind": "phrase", "phrase": "go go"],
                                                                                "action": ["press": "Send"]])], [DesktopToolCall(name: "done", args: ["summary": "x"])]])
        _ = await agent.run(transcript: "when I say go go, press Send", timing: DesktopTiming())
        XCTAssertEqual(answered, false)
        XCTAssertNil(outcome ?? nil, "no rule fires while the question waits")
        XCTAssertTrue(screen.performed.isEmpty)
        XCTAssertTrue(store.rules.filter { $0.trigger == .phrase("go go") }.isEmpty, "the snap was not a yes")
    }

    func testS6TwoSnapsHalfASecondApartFireOnlyTheFirst() async {
        store.save(soundRule(.snap))
        store.save(soundRule(.clap))
        let first = agent.startTrigger(DesktopTriggerEvent(.snap, at: clock))
        XCTAssertNotNil(first)
        _ = await first?.value
        clock = clock.addingTimeInterval(0.5)
        XCTAssertNil(agent.startTrigger(DesktopTriggerEvent(.clap, at: clock)))
        XCTAssertNil(agent.startTrigger(DesktopTriggerEvent(.snap, at: clock)))
        XCTAssertEqual(screen.performed.count, 1)
    }

    func testS7ASnapDuringTheCountdownCancelsAndNothingIsSent() async {
        store.save(soundRule(.clap, sends: true))
        store.save(soundRule(.snap, sends: false))
        var fired = false
        agent.sleeper = { [unowned self] seconds in
            clock = clock.addingTimeInterval(seconds)
            if !fired { fired = true; XCTAssertNil(agent.startTrigger(DesktopTriggerEvent(.snap, at: clock))) }
        }
        let result = await agent.startTrigger(DesktopTriggerEvent(.clap, at: clock))?.value
        XCTAssertEqual(result?.kind, .stopped)
        XCTAssertEqual(result?.summary, "Cancelled, nothing was sent.")
        XCTAssertTrue(screen.performed.isEmpty)
    }

    // MARK: S12

    private func save(_ kind: String, press: String = "Send", extra: [String: Any] = [:]) -> DesktopToolCall {
        var args: [String: Any] = ["op": "save", "trigger": ["kind": kind], "action": ["press": press]]
        for (key, value) in extra { args[key] = value }
        return DesktopToolCall(name: "trigger_rule", args: args)
    }

    private func ask(_ text: String, _ call: DesktopToolCall) async -> DesktopAgentResult {
        provider = FakeProvider([[call], [DesktopToolCall(name: "done", args: ["summary": "x"])]])
        return await agent.run(transcript: text, timing: DesktopTiming())
    }

    func testS12TheToolSavesEachSoundKindFromTheUsersWords() async {
        agent.confirm = { _ in true }
        _ = await ask("from now on, when I snap my fingers, press Send", save("snap"))
        _ = await ask("whenever I double snap, press Send", save("double_snap"))
        _ = await ask("from now on, when I clap, press Send", save("clap"))
        XCTAssertEqual(Set(store.rules.map(\.trigger)), [.snap, .doubleSnap, .clap])
        XCTAssertTrue(store.rules.allSatisfy { $0.app == "com.apple.mail" })
    }

    func testS12TheWordsThatNameEachSound() async {
        agent.confirm = { _ in true }
        for (said, kind, trigger) in [("when I click my fingers, press Send", "snap", DesktopTrigger.snap),
                                      ("when I am snapping, press Send", "snap", .snap),
                                      ("when I snap twice, press Send", "double_snap", .doubleSnap),
                                      ("when I double snap, press Send", "double_snap", .doubleSnap)] {
            store.remove(id: store.rules.first?.id ?? UUID())
            _ = await ask(said, save(kind))
            XCTAssertEqual(store.rules.first?.trigger, trigger, said)
        }
    }

    func testS12WordsThatDoNotNameTheSoundAreRefused() async {
        agent.confirm = { _ in true }
        for (said, kind) in [("when I do my thing, press Send", "snap"), ("when I snap, press Send", "clap"), ("when I clap, press Send", "double_snap"),
                             ("when I double snap, press Send", "snap"), ("when I snap, press Send", "double_snap")] {
            let result = await ask(said, save(kind))
            XCTAssertEqual(result.summary, "I can only make a rule from your own words.", "\(said) as \(kind)")
        }
        XCTAssertTrue(store.rules.isEmpty)
        let unknown = await ask("when I whistle, press Send", save("whistle"))
        XCTAssertTrue(unknown.summary.contains("clap"), unknown.summary)
    }

    func testS12ASoundRuleCanBeForgotten() async {
        store.save(soundRule(.clap))
        let result = await ask("forget the clap", DesktopToolCall(name: "trigger_rule", args: ["op": "forget", "trigger": ["kind": "clap"]]))
        XCTAssertTrue(result.summary.contains("clap"), result.summary)
        XCTAssertTrue(store.rules.isEmpty)
    }
}
