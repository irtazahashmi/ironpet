import XCTest
@testable import IronPetKit

final class TeamsRosterTests: XCTestCase {
    private func read(_ dump: String) -> CallRoster? { TeamsRosterParser.parse(windows: TeamsFixtures.windows(dump)) }

    // MARK: Parser, against windows saved from a real call (S5)

    func testGalleryNamesTheMarkedTile() throws {
        let roster = try XCTUnwrap(read(TeamsFixtures.galleryTomas))
        XCTAssertEqual(roster.localName, "Mara Lindqvist")
        XCTAssertEqual(Set(roster.tiles.map(\.name)), ["Mara Lindqvist", "Ines Duarte", "Tomas Berg"])
        XCTAssertEqual(roster.activeSpeaker, "Tomas Berg")
        XCTAssertEqual(try XCTUnwrap(read(TeamsFixtures.galleryInes)).activeSpeaker, "Ines Duarte")
    }

    func testGalleryWithNobodyMarkedNamesNoOne() throws {
        XCTAssertNil(try XCTUnwrap(read(TeamsFixtures.galleryNobody)).activeSpeaker)
    }

    func testSpeakerViewNamesTheMarkedTile() throws {
        XCTAssertEqual(try XCTUnwrap(read(TeamsFixtures.speakerTomas)).activeSpeaker, "Tomas Berg")
        XCTAssertEqual(try XCTUnwrap(read(TeamsFixtures.speakerInes)).activeSpeaker, "Ines Duarte")
    }

    func testTwoPersonCallTakesTheUsersNameFromTheSelfView() throws {
        let roster = try XCTUnwrap(read(TeamsFixtures.twoPersonTomas))
        XCTAssertEqual(roster.localName, "Mara Lindqvist")
        XCTAssertEqual(roster.activeSpeaker, "Tomas Berg")
        XCTAssertNil(try XCTUnwrap(read(TeamsFixtures.twoPersonNobody)).activeSpeaker)
    }

    func testTwoDifferentPeopleMarkedNameNoOne() throws {
        XCTAssertNil(try XCTUnwrap(read(TeamsFixtures.speakerTwoMarked)).activeSpeaker)
    }

    func testTheUsersOwnMarkedTileNamesNoOne() throws {
        let dump = TeamsFixtures.galleryTomas.replacingOccurrences(of: "Tomas Berg (Guest), Context menu", with: "Mara Lindqvist, Context menu")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    func testNamesAreComparedExactly() throws {
        let dump = TeamsFixtures.galleryTomas.replacingOccurrences(of: "Tomas Berg (Guest), Context menu", with: "Tomás Berg (Guest), Context menu")
        XCTAssertEqual(try XCTUnwrap(read(dump)).activeSpeaker, "Tomás Berg")
    }

    func testEachTileKeepsItsRectangle() throws {
        let roster = try XCTUnwrap(read(TeamsFixtures.galleryTomas))
        let tile = try XCTUnwrap(roster.tiles.first { $0.name == "Ines Duarte" })
        XCTAssertEqual(tile.frame, CallFrame(x: 1480, y: 308, width: 659, height: 371))
        XCTAssertEqual(roster.windowFrame, CallFrame(x: 819, y: 51, width: 1803, height: 1127))
    }

    // MARK: Titles

    func testTitleGivesTheNameWithoutLabelsOrStates() {
        XCTAssertEqual(TeamsRosterParser.name(fromTitle: "Ines Duarte (Guest), video is on, Context menu is available"), "Ines Duarte")
        XCTAssertEqual(TeamsRosterParser.name(fromTitle: "Ines Duarte, muted, Context menu is available"), "Ines Duarte")
        XCTAssertEqual(TeamsRosterParser.name(fromTitle: "Lindqvist, Mara (Guest), muted, video is on, Context menu is available"), "Lindqvist, Mara")
        XCTAssertNil(TeamsRosterParser.name(fromTitle: "Meeting info"))
        XCTAssertNil(TeamsRosterParser.name(fromTitle: " (Guest), Context menu is available"))
    }

    func testOnlyTileTitlesAreKept() {
        XCTAssertTrue(TeamsRosterParser.isTileTitle("Ines Duarte, Context menu is available"))
        XCTAssertTrue(TeamsRosterParser.isTileTitle("Myself video, Mara Lindqvist, Unmuted, Has context menu"))
        XCTAssertFalse(TeamsRosterParser.isTileTitle("Meeting info"))
    }

    func testNameLabelIsUsedOnlyWhenTheTitleGivesNoName() throws {
        let dump = TeamsFixtures.galleryTomas.replacingOccurrences(of: "Title=Tomas Berg (Guest), Context menu is available", with: "Title=(Guest), Context menu is available")
        XCTAssertEqual(try XCTUnwrap(read(dump)).activeSpeaker, "Tomas Berg")
    }

    // MARK: Fail closed (S4)

    func testMissingClassNamesNoOne() throws {
        let dump = TeamsFixtures.galleryTomas.replacingOccurrences(of: "vdi-frame-occlusion", with: "vdi-frame-renamed")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    func testTileWithNoReadableNameMakesTheReadNil() {
        let dump = TeamsFixtures.galleryTomas
            .replacingOccurrences(of: "Title=Tomas Berg (Guest), Context menu is available", with: "Title=(Guest), Context menu is available")
            .replacingOccurrences(of: "Value=Tomas Berg (Guest)", with: "Value=")
        XCTAssertNil(read(dump))
    }

    func testWindowWithoutTheUsersTileIsNotARoster() {
        XCTAssertNil(read(TeamsFixtures.galleryTomas.replacingOccurrences(of: "Myself video, ", with: "Somebody video, ")))
        XCTAssertNil(TeamsRosterParser.parse(windows: []))
    }

    func testUnreadableUserTileMakesTheReadNil() {
        XCTAssertNil(read(TeamsFixtures.galleryTomas.replacingOccurrences(of: ", Unmuted, Has context menu", with: ", Has context menu")))
    }

    func testTwoUsersNamesMakeTheReadNil() {
        let dump = TeamsFixtures.galleryTomas.replacingOccurrences(of: "Title=Ines Duarte (Guest), video is on, Context menu is available",
                                                                  with: "Title=Myself video, Ines Duarte, Unmuted, Has context menu")
        XCTAssertNil(read(dump))
    }

    // MARK: With the shared matcher (S1 to S4)

    private func voice(_ id: Int, name: String? = nil, personId: String? = nil) -> MeetingSpeaker {
        MeetingSpeaker(id: id, centroid: [Float(id)], seconds: 30, name: name, personId: personId)
    }

    /// One read a second of the saved windows, in the order given, 10 seconds each.
    private func timeline(_ dumps: [String]) -> SpeakerTimeline {
        var timeline = SpeakerTimeline()
        for (index, dump) in dumps.enumerated() {
            for second in 0..<10 { timeline.record(at: TimeInterval(index * 10 + second), speaker: read(dump)?.activeSpeaker) }
        }
        return timeline
    }

    func testAnUnknownVoiceInATwoPersonCallGetsTheNameTeamsShowed() {
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.nameFromCall(turns: [1: [0...9]], timeline: timeline([TeamsFixtures.twoPersonTomas]))
        XCTAssertEqual(table.speaker(1)?.name, "Tomas Berg")
    }

    func testSeveralUnknownVoicesSpeakingInTurnEachGetTheirName() {
        let line = timeline([TeamsFixtures.galleryTomas, TeamsFixtures.galleryInes, TeamsFixtures.speakerTomas, TeamsFixtures.speakerInes])
        var table = MeetingSpeakerTable(speakers: [voice(1), voice(2)])
        table.nameFromCall(turns: [1: [0...9, 20...29], 2: [10...19, 30...39]], timeline: line)
        XCTAssertEqual(table.speakers.map(\.name), ["Tomas Berg", "Ines Duarte"])
    }

    func testAVoiceWithAStoredVoiceprintKeepsItsName() {
        var table = MeetingSpeakerTable(speakers: [voice(1, name: "Anna Weiss", personId: "p1")])
        table.nameFromCall(turns: [1: [0...9]], timeline: timeline([TeamsFixtures.galleryTomas]))
        XCTAssertEqual(table.speaker(1)?.name, "Anna Weiss")
    }

    func testAnUnreadableWindowOrNoMarkedTileLeavesTheVoiceUnnamed() {
        let unreadable = TeamsFixtures.galleryTomas.replacingOccurrences(of: "Myself video, ", with: "Somebody video, ")
        for dump in [unreadable, TeamsFixtures.galleryNobody] {
            var table = MeetingSpeakerTable(speakers: [voice(1)])
            table.nameFromCall(turns: [1: [0...9]], timeline: timeline([dump]))
            XCTAssertNil(table.speaker(1)?.name)
            XCTAssertTrue(table.speaker(1)?.needsName ?? false)
        }
    }
}
