import XCTest
@testable import IronPetCore

/// Part AG: the Speak replies switch and the one gate behind it (S271 to S277).
@MainActor
final class DesktopSpeakGateTests: XCTestCase {
    private func context(speechOn: Bool = true, quiet: Bool = false, voice: Bool = false, reading: Bool = false, chat: Bool = false,
                         setting: Bool = true) -> DesktopEndNotice.SpeakContext {
        DesktopEndNotice.SpeakContext(speechOn: speechOn, quiet: quiet, voiceModeActive: voice, chatReading: reading, startedByChat: chat, speakReplies: setting)
    }

    // S271
    func testTheSettingIsOffByDefaultAndAMissingKeyDecodesToOff() async throws {
        XCTAssertFalse(Config.DesktopControl().speakReplies)
        XCTAssertFalse(try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true}"#.utf8)).speakReplies)
        XCTAssertTrue(try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"speakReplies":true}"#.utf8)).speakReplies)
        var control = Config.DesktopControl()
        control.speakReplies = true
        XCTAssertTrue(try JSONDecoder().decode(Config.DesktopControl.self, from: JSONEncoder().encode(control)).speakReplies)
    }

    // S272
    func testWithTheSettingOffOnlyAVoiceModeReplySpeaks() async {
        let off = context(setting: false)
        XCTAssertFalse(DesktopSpeakGate.speaks(origin: .helperNotice, setting: false, context: off))
        XCTAssertFalse(DesktopSpeakGate.speaks(origin: .helperQuestion, setting: false, context: off))
        XCTAssertFalse(DesktopSpeakGate.speaks(origin: .handoverReply, setting: false, context: off))
        XCTAssertTrue(DesktopSpeakGate.speaks(origin: .voiceModeReply, setting: false, context: off))
    }

    func testWithTheSettingOnEveryOriginFollowsTodaysRules() async {
        let on = context()
        for origin in DesktopSpeakGate.Origin.allCases { XCTAssertTrue(DesktopSpeakGate.speaks(origin: origin, setting: true, context: on), "\(origin)") }
        for blocked in [context(speechOn: false), context(quiet: true), context(voice: true), context(reading: true), context(chat: true)] {
            XCTAssertFalse(DesktopSpeakGate.speaks(origin: .helperNotice, setting: true, context: blocked))
            XCTAssertFalse(DesktopSpeakGate.speaks(origin: .helperQuestion, setting: true, context: blocked))
        }
    }

    func testTheEndNoticeAndTheQuestionAskTheGate() async {
        let notice = DesktopEndNotice(text: "Opened YouTube.", spoken: "Opened YouTube.", kind: .notice, closable: true)
        XCTAssertFalse(DesktopEndNotice.speaks(notice, context: context(setting: false)))
        XCTAssertTrue(DesktopEndNotice.speaks(notice, context: context(setting: true)))
        let question = DesktopEndNotice(text: "Send it?", spoken: "Send it?", kind: .approval, closable: true)
        XCTAssertFalse(DesktopEndNotice.speaks(question, context: context(setting: false)))
    }

    // S273: the helper's three call sites ask the gate, and nothing else in the helper's sources speaks.
    func testNoOtherHelperCodeCallsSay() async throws {
        var root = URL(fileURLWithPath: #filePath)
        while root.lastPathComponent != "Tests" { root.deleteLastPathComponent() }
        let desktop = root.deletingLastPathComponent().appendingPathComponent("Sources/IronPet/Desktop")
        var calls = 0
        for case let url as URL in FileManager.default.enumerator(at: desktop, includingPropertiesForKeys: nil)! where url.pathExtension == "swift" {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("voice.say(") {
                calls += 1
                let before = lines[max(0, index - 6)...index].joined(separator: "\n")
                XCTAssertTrue(before.contains("speaks"), "\(url.lastPathComponent):\(index + 1) says a line without asking the gate")
            }
        }
        XCTAssertEqual(calls, 3, "end notice, dollar notice and question")
    }

    // S275
    func testTheHandoverCardKeepsTheFirstSentencesAndPointsToTheChat() async throws {
        let short = try XCTUnwrap(DesktopHandoverReplyCard.text(reply: "You have three emails. One is from Nora."))
        XCTAssertEqual(short, "You have three emails. One is from Nora.\nFull reply in the chat.")
        let long = (1...30).map { "Sentence number \($0) is here." }.joined(separator: " ")
        let card = try XCTUnwrap(DesktopHandoverReplyCard.text(reply: long))
        let body = card.replacingOccurrences(of: "\nFull reply in the chat.", with: "")
        XCTAssertLessThanOrEqual(body.count, 280)
        XCTAssertTrue(body.hasSuffix("."), body)
        XCTAssertNil(DesktopHandoverReplyCard.text(reply: "  \n "))
    }

    // S276 and S277
    func testTheEchoGuardKeepsWorkingAndNeverMutesAStopWord() async {
        let guardrail = DesktopEchoGuard()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        guardrail.began("Opened YouTube.", at: t0)
        guardrail.ended(at: t0.addingTimeInterval(1))
        XCTAssertTrue(guardrail.isEcho("Opened YouTube.", at: t0.addingTimeInterval(0.5)))
        XCTAssertTrue(guardrail.isEcho("Opened YouTube.", at: t0.addingTimeInterval(2.9)))
        XCTAssertFalse(guardrail.isEcho("Opened YouTube.", at: t0.addingTimeInterval(1 + DesktopEchoGuard.tail + DesktopEchoGuard.lag + 0.6)))
        XCTAssertTrue(guardrail.isEcho("opened you", at: t0.addingTimeInterval(0.5)))
        XCTAssertFalse(guardrail.isEcho("open my calendar", at: t0.addingTimeInterval(0.5)))

        let cost = DesktopEchoGuard()
        cost.began("This task has cost about $1.00 so far. Say stop to end it.", at: t0)
        XCTAssertFalse(cost.isEcho("stop", at: t0.addingTimeInterval(2)), "his stop is not muted by a line that merely contains the word")

        let own = DesktopEchoGuard()
        own.began("Stop: you said stop.", at: t0)
        XCTAssertTrue(own.isEcho("stop", at: t0.addingTimeInterval(1)), "a line that starts with the word can be its echo")
    }
}
