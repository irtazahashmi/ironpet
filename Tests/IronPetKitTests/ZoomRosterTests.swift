import XCTest
@testable import IronPetKit

final class ZoomRosterTests: XCTestCase {
    private func read(_ dump: String) -> CallRoster? { ZoomRosterParser.parse(windows: ZoomFixtures.windows(dump)) }

    // MARK: Parser, against windows saved from real calls (S5)

    func testSpeakerViewNamesThePromotedTile() throws {
        let roster = try XCTUnwrap(read(ZoomFixtures.speakerView))
        XCTAssertEqual(roster.localName, "Mara Lindqvist")
        XCTAssertEqual(roster.tiles.count, 4)
        XCTAssertEqual(roster.activeSpeaker, "Tomás Berg")
    }

    func testTwoNamesThatDifferByAnAccentStayTwoNames() throws {
        let roster = try XCTUnwrap(read(ZoomFixtures.speakerView))
        XCTAssertEqual(Set(roster.tiles.map(\.name)), ["Tomás Berg", "Tomas Berg", "Mara Lindqvist"])
        XCTAssertNotEqual(roster.activeSpeaker, "Tomas Berg")
        // The same window with the accented person muted and the other promoted names the other person.
        let swapped = ZoomFixtures.speakerView
            .replacingOccurrences(of: "Tomás Berg, Computer audio unmuted | RoleDescription=Video render | Focused=0 | Position=(612", with: "Tomas Berg, Computer audio unmuted | RoleDescription=Video render | Focused=0 | Position=(612")
            .replacingOccurrences(of: "Description=Tomás Berg | RoleDescription=text | Focused=0 | Position=(617", with: "Description=Tomas Berg | RoleDescription=text | Focused=0 | Position=(617")
        XCTAssertEqual(try XCTUnwrap(read(swapped)).activeSpeaker, "Tomas Berg")
    }

    func testGalleryWithShareNamesTheOneRemoteWithAMicrophoneOn() throws {
        let roster = try XCTUnwrap(read(ZoomFixtures.galleryWithShare))
        XCTAssertEqual(roster.tiles.count, 5)
        // Mara Lindqvist is unmuted too, but she is the user of this Mac.
        XCTAssertEqual(roster.activeSpeaker, "Ines Duarte")
        XCTAssertEqual(roster.tiles.first { $0.name == "Jonas Ekholm" }?.micOn, false)
    }

    func testEachTileKeepsItsRectangle() throws {
        let roster = try XCTUnwrap(read(ZoomFixtures.galleryThree))
        let tile = try XCTUnwrap(roster.tiles.first { $0.name == "Tomas Berg" })
        XCTAssertEqual(tile.frame, CallFrame(x: 1160, y: 735, width: 1120, height: 630))
        XCTAssertEqual(roster.windowFrame, CallFrame(x: 0, y: 31, width: 3440, height: 1409))
    }

    func testGalleryWithNobodyUnmutedNamesNoOne() throws {
        XCTAssertNil(try XCTUnwrap(read(ZoomFixtures.galleryThree)).activeSpeaker)
    }

    func testGalleryWithOneRemoteUnmuted() throws {
        let dump = ZoomFixtures.galleryThree.replacingOccurrences(of: "Tomas Berg, Computer audio muted", with: "Tomas Berg, Computer audio unmuted")
        XCTAssertEqual(try XCTUnwrap(read(dump)).activeSpeaker, "Tomas Berg")
    }

    func testGalleryWithTwoRemotesUnmutedNamesNoOne() throws {
        let dump = ZoomFixtures.galleryThree
            .replacingOccurrences(of: "Tomas Berg, Computer audio muted", with: "Tomas Berg, Computer audio unmuted")
            .replacingOccurrences(of: "Tomás Berg, Computer audio muted", with: "Tomás Berg, Computer audio unmuted")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    func testOnlyTheLocalUserUnmutedNamesNoOne() throws {
        let dump = ZoomFixtures.galleryThree.replacingOccurrences(of: "Mara Lindqvist, Computer audio muted", with: "Mara Lindqvist, Computer audio unmuted")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    // MARK: Fail closed (S4)

    func testPromotedLocalUserOrMutedTileNamesNoOne() throws {
        let local = ZoomFixtures.speakerView
            .replacingOccurrences(of: "Description=Tomás Berg, Computer audio unmuted | RoleDescription=Video render | Focused=0 | Position=(612", with: "Description=Mara Lindqvist, Computer audio unmuted | RoleDescription=Video render | Focused=0 | Position=(612")
            .replacingOccurrences(of: "Description=Tomás Berg | RoleDescription=text | Focused=0 | Position=(617", with: "Description=Mara Lindqvist | RoleDescription=text | Focused=0 | Position=(617")
        XCTAssertNil(try XCTUnwrap(read(local)).activeSpeaker)
        let muted = ZoomFixtures.speakerView.replacingOccurrences(of: "Tomás Berg, Computer audio unmuted | RoleDescription=Video render | Focused=0 | Position=(612", with: "Tomás Berg, Computer audio muted | RoleDescription=Video render | Focused=0 | Position=(612")
        XCTAssertNil(try XCTUnwrap(read(muted)).activeSpeaker)
    }

    func testATileItCannotReadFailsTheWholeRead() {
        let odd = ZoomFixtures.galleryThree.replacingOccurrences(of: "Tomas Berg, Computer audio muted", with: "Tomas Berg, Computer audio paused")
        XCTAssertNil(read(odd))
        let renamed = ZoomFixtures.galleryThree.replacingOccurrences(of: "Description=Tomas Berg | RoleDescription=text", with: "Description=T. Berg | RoleDescription=text")
        XCTAssertNil(read(renamed))
    }

    func testNoMeetingWindowIsNotARoster() {
        XCTAssertNil(read(ZoomFixtures.galleryThree.replacingOccurrences(of: "zm.meeting.window.main", with: "zm.other")))
        XCTAssertNil(ZoomRosterParser.parse(windows: []))
    }

    func testUnknownLocalUserNamesNoOne() throws {
        let dump = ZoomFixtures.galleryWithShare.replacingOccurrences(of: ", In a Zoom Meeting", with: ", In a webinar")
        let roster = try XCTUnwrap(read(dump))
        XCTAssertNil(roster.localName)
        XCTAssertNil(roster.activeSpeaker)
    }

    func testARemoteWithTheUsersExactNameNamesNoOne() throws {
        let dump = ZoomFixtures.galleryWithShare.replacingOccurrences(of: "Sofia Marek", with: "Mara Lindqvist")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    func testLargeTileWithoutItsSmallTileIsNotUnderstood() throws {
        let dump = ZoomFixtures.speakerView.replacingOccurrences(of: "Tomás Berg, Computer audio unmuted, Video off", with: "Tomas Berg, Computer audio unmuted, Video off")
            .replacingOccurrences(of: "Description=Tomás Berg | RoleDescription=text | Focused=0 | Position=(1808", with: "Description=Tomas Berg | RoleDescription=text | Focused=0 | Position=(1808")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    func testANameWithACommaIsReadWhole() throws {
        let dump = ZoomFixtures.galleryThree.replacingOccurrences(of: "Tomas Berg", with: "Berg, Tomas")
            .replacingOccurrences(of: "Berg, Tomas, Computer audio muted", with: "Berg, Tomas, Computer audio unmuted")
        XCTAssertEqual(try XCTUnwrap(read(dump)).activeSpeaker, "Berg, Tomas")
    }
}

final class CallVoiceNamingTests: XCTestCase {
    private func timeline(_ shown: [(TimeInterval, String?)]) -> SpeakerTimeline {
        var timeline = SpeakerTimeline()
        for (time, name) in shown { timeline.record(at: time, speaker: name) }
        return timeline
    }

    /// One sample a second, from `from` to `to`, all showing `name`.
    private func run(_ name: String?, _ from: Int, _ to: Int) -> [(TimeInterval, String?)] {
        (from..<to).map { (TimeInterval($0), name) }
    }

    private func voice(_ id: Int, name: String? = nil, personId: String? = nil) -> MeetingSpeaker {
        MeetingSpeaker(id: id, centroid: [Float(id)], seconds: 30, name: name, personId: personId)
    }

    // MARK: S1 and S2

    func testAnUnknownVoiceGetsTheNameZoomShowedWhileItSpoke() {
        let line = timeline(run("Tomas Berg", 0, 20))
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.nameFromCall(turns: [1: [2...8, 10...15]], timeline: line)
        XCTAssertEqual(table.speaker(1)?.name, "Tomas Berg")
        XCTAssertFalse(table.speaker(1)?.needsName ?? true)
    }

    func testSeveralVoicesSpeakingInTurnEachGetTheirOwnName() {
        let line = timeline(run("Tomas Berg", 0, 10) + run("Ines Duarte", 10, 20) + run("Jonas Ekholm", 20, 30))
        var table = MeetingSpeakerTable(speakers: [voice(1), voice(2), voice(3)])
        table.nameFromCall(turns: [1: [0...9], 2: [10...19], 3: [20...29]], timeline: line)
        XCTAssertEqual(table.speakers.map(\.name), ["Tomas Berg", "Ines Duarte", "Jonas Ekholm"])
    }

    func testTheMajorityOverTheVoicesSegmentsDecides() {
        // Two stray seconds of another person inside the first turn, which Zoom showed late.
        let line = timeline(run("Tomas Berg", 0, 4) + run("Ines Duarte", 4, 6) + run("Tomas Berg", 6, 12))
        XCTAssertEqual(CallVoiceNaming.name(forTurns: [0...11], in: line), "Tomas Berg")
    }

    func testTwoPeopleThatDifferByAnAccentAreNotMerged() {
        let line = timeline(run("Tomás Berg", 0, 10) + run("Tomas Berg", 10, 20))
        var table = MeetingSpeakerTable(speakers: [voice(1), voice(2)])
        table.nameFromCall(turns: [1: [0...9], 2: [10...19]], timeline: line)
        XCTAssertEqual(table.speaker(1)?.name, "Tomás Berg")
        XCTAssertEqual(table.speaker(2)?.name, "Tomas Berg")
    }

    // MARK: S3

    func testAVoiceWithAStoredVoiceprintKeepsItsName() {
        let line = timeline(run("Tomas Berg", 0, 20))
        var table = MeetingSpeakerTable(speakers: [voice(1, name: "Anna Weiss", personId: "p1")])
        table.nameFromCall(turns: [1: [0...19]], timeline: line)
        XCTAssertEqual(table.speaker(1)?.name, "Anna Weiss")
        XCTAssertEqual(table.speaker(1)?.personId, "p1")
    }

    func testANameTheUserGaveIsNotReplaced() {
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.setName(1, "My Own Choice")
        table.nameFromCall(turns: [1: [0...19]], timeline: timeline(run("Tomas Berg", 0, 20)))
        XCTAssertEqual(table.speaker(1)?.name, "My Own Choice")
    }

    func testIgnoredAndMixedVoicesStayUnnamed() {
        var table = MeetingSpeakerTable(speakers: [voice(1), voice(2)])
        table.dismiss(1, mixed: false)
        table.dismiss(2, mixed: true)
        table.nameFromCall(turns: [1: [0...19], 2: [0...19]], timeline: timeline(run("Tomas Berg", 0, 20)))
        XCTAssertEqual(table.speakers.map(\.name), [nil, nil])
    }

    func testLaterEvidenceCanCorrectACallName() {
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.nameFromCall(turns: [1: [0...5]], timeline: timeline(run("Ines Duarte", 0, 6)))
        XCTAssertEqual(table.speaker(1)?.name, "Ines Duarte")
        table.nameFromCall(turns: [1: [0...5, 10...40]], timeline: timeline(run("Ines Duarte", 0, 6) + run("Tomas Berg", 10, 40)))
        XCTAssertEqual(table.speaker(1)?.name, "Tomas Berg")
    }

    // MARK: S4

    func testNoSamplesLeavesTheVoiceAsItIs() {
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.nameFromCall(turns: [1: [0...19]], timeline: SpeakerTimeline())
        XCTAssertNil(table.speaker(1)?.name)
        XCTAssertTrue(table.speaker(1)?.needsName ?? false)
    }

    func testAWindowThatCouldNotBeReadNamesNoOne() {
        XCTAssertNil(CallVoiceNaming.name(forTurns: [0...19], in: timeline(run(nil, 0, 20))))
    }

    func testAnEvenSplitNamesNoOne() {
        let line = timeline(run("Tomas Berg", 0, 5) + run("Ines Duarte", 5, 10))
        XCTAssertNil(CallVoiceNaming.name(forTurns: [0...10], in: line))
    }

    func testTimeWithNoClearSpeakerCountsAgainstEveryName() {
        // Zoom clearly showed Tomas Berg for 3 of the voice's 12 seconds.
        let line = timeline(run("Tomas Berg", 0, 3) + run(nil, 3, 12))
        XCTAssertNil(CallVoiceNaming.name(forTurns: [0...12], in: line))
    }

    func testTooLittleEvidenceNamesNoOne() {
        XCTAssertNil(CallVoiceNaming.name(forTurns: [0...1], in: timeline(run("Tomas Berg", 0, 1))))
    }

    func testAGapInReadsIsNotFilledIn() {
        // Reads at 0 s and 30 s cover 2 s each, not the 30 s between them.
        let line = timeline([(0, "Tomas Berg"), (30, "Tomas Berg")])
        XCTAssertEqual(line.seconds(in: 0...32)["Tomas Berg"], 4)
    }

    func testAVoiceWithNoTurnsOrNoSpeakingIsUntouched() {
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.nameFromCall(turns: [:], timeline: timeline(run("Tomas Berg", 0, 20)))
        XCTAssertNil(table.speaker(1)?.name)
    }
}
