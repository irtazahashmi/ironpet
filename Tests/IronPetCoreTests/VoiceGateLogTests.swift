import XCTest
@testable import IronPetCore

/// S67: the in-memory log of the voice gate's decisions, and its one-line form.
@MainActor
final class VoiceGateLogTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    private func decision(_ ago: TimeInterval, _ source: VoiceGateDecision.Source = .helper, _ verdict: VoiceGateVerdict? = nil,
                          _ outcome: VoiceGateDecision.Outcome = .dropped, text: String = "x") -> VoiceGateDecision {
        VoiceGateDecision(at: now.addingTimeInterval(-ago), source: source, text: text, verdict: verdict, outcome: outcome)
    }

    func testEntriesOlderThanAnHourAreGoneAndTheNewestComeFirst() async {
        let log = VoiceGateLog()
        log.record(decision(3700, text: "old"))
        log.record(decision(600, text: "a"))
        log.record(decision(60, text: "b"))
        XCTAssertEqual(log.entries(at: now).map(\.text), ["b", "a"])
    }

    func testAtMostTwoHundredStay() async {
        let log = VoiceGateLog()
        for index in 0..<250 { log.record(decision(Double(250 - index), text: "\(index)")) }
        let entries = log.entries(at: now)
        XCTAssertEqual(entries.count, 200)
        XCTAssertEqual(entries.first?.text, "249")
        XCTAssertEqual(entries.last?.text, "50")
    }

    func testOnlyTheHelpersDroppedSentencesAreListedUpToTwenty() async {
        let log = VoiceGateLog()
        let noise = VoiceGateVerdict(basis: .model, label: .noise, confidence: 0.97)
        log.record(decision(10, .voiceMode, noise))
        log.record(decision(20, .helper, noise, .sent))
        for index in 0..<25 { log.record(decision(Double(100 + index), .helper, noise, .dropped, text: "d\(index)")) }
        let dropped = log.droppedHelperSentences(at: now)
        XCTAssertEqual(dropped.count, 20)
        XCTAssertTrue(dropped.allSatisfy { $0.source == .helper && $0.outcome == .dropped })
    }

    func testOnRecordGetsTheWholeDecision() async {
        let log = VoiceGateLog()
        var got: [VoiceGateDecision] = []
        log.onRecord = { got.append($0) }
        let made = decision(1, text: "open Safari")
        log.record(made)
        XCTAssertEqual(got, [made])
    }

    func testTheLineFormats() async {
        func noise(_ value: Float) -> VoiceGateVerdict { VoiceGateVerdict(basis: .model, label: .noise, confidence: value) }
        let command = VoiceGateVerdict(basis: .model, label: .command, confidence: 0.93)
        XCTAssertEqual(VoiceGateLog.line(for: decision(1, .helper, noise(0.97), .dropped)), "helper, noise 0.97, dropped")
        XCTAssertEqual(VoiceGateLog.line(for: decision(1, .voiceMode, command, .replyStopped)), "voice mode, command 0.93, reply stopped")
        XCTAssertEqual(VoiceGateLog.line(for: decision(1, .voiceMode, noise(0.62), .replyResumed)), "voice mode, noise 0.62, reply resumed")
        XCTAssertEqual(VoiceGateLog.line(for: decision(1, .voiceMode, VoiceGateVerdict(basis: .noWords), .dropped)), "voice mode, no words, dropped")
        XCTAssertEqual(VoiceGateLog.line(for: decision(1, .helper, VoiceGateVerdict(basis: .noModel), .sent)), "helper, no model, sent")
        XCTAssertEqual(VoiceGateLog.line(for: decision(1, .helper, nil, .bypassed("stop or wait word"))), "helper, not gated (stop or wait word)")
    }

    func testTheLineNeverHoldsTheWords() async {
        let line = VoiceGateLog.line(for: decision(1, .helper, VoiceGateVerdict(basis: .model, label: .noise, confidence: 0.97), .dropped, text: "my secret words"))
        XCTAssertFalse(line.contains("secret"))
    }
}
