import XCTest
@testable import IronPetKit

final class MeetRosterTests: XCTestCase {
    private func read(_ dump: String) -> CallRoster? { MeetRosterParser.parse(windows: MeetFixtures.pages(dump)) }

    private let speaking = MeetRosterParser.MeetClasses.speaking

    // MARK: Parser, against pages saved from a real call (S5)

    func testGridNamesTheMarkedTile() throws {
        let roster = try XCTUnwrap(read(MeetFixtures.gridInesMarked))
        XCTAssertEqual(roster.localName, "Mara Lindqvist")
        XCTAssertEqual(Set(roster.tiles.map(\.name)), ["Ines Duarte", "Tomas Berg", "Mara Lindqvist"])
        XCTAssertEqual(roster.activeSpeaker, "Ines Duarte")
        XCTAssertEqual(try XCTUnwrap(read(MeetFixtures.gridTomasMarked)).activeSpeaker, "Tomas Berg")
    }

    func testNamesComeFromTheLabelWhenNoTileHasAButton() throws {
        XCTAssertEqual(try XCTUnwrap(read(MeetFixtures.gridLabelsOnly)).activeSpeaker, "Ines Duarte")
    }

    func testOneRemotePersonWithAFloatingTileOfTheUser() throws {
        let roster = try XCTUnwrap(read(MeetFixtures.oneRemoteMarked))
        XCTAssertEqual(roster.localName, "Mara Lindqvist")
        XCTAssertEqual(roster.tiles.map(\.name), ["Ines Duarte"])
        XCTAssertEqual(roster.activeSpeaker, "Ines Duarte")
    }

    func testTheUsersOwnMarkedTileNamesNoOne() throws {
        let grid = try XCTUnwrap(read(MeetFixtures.gridLocalMarked))
        XCTAssertEqual(grid.localName, "Mara Lindqvist")
        XCTAssertNil(grid.activeSpeaker)
        XCTAssertNil(try XCTUnwrap(read(MeetFixtures.oneRemoteLocalMarked)).activeSpeaker)
    }

    func testAFloatingTileWithAnAvatarIsTheUsersToo() throws {
        let roster = try XCTUnwrap(read(MeetFixtures.floatingWithoutCamera))
        XCTAssertEqual(roster.localName, "Mara Lindqvist")
        XCTAssertNil(roster.activeSpeaker)
    }

    func testNamesAreComparedExactly() throws {
        let dump = MeetFixtures.gridLabelsOnly.replacingOccurrences(of: "Value=Ines Duarte", with: "Value=Inés Duarte")
        XCTAssertEqual(try XCTUnwrap(read(dump)).activeSpeaker, "Inés Duarte")
    }

    func testEachTileKeepsItsRectangle() throws {
        let roster = try XCTUnwrap(read(MeetFixtures.gridInesMarked))
        let tile = try XCTUnwrap(roster.tiles.first { $0.name == "Tomas Berg" })
        XCTAssertEqual(tile.frame, CallFrame(x: 612, y: 249, width: 582, height: 1036))
        XCTAssertEqual(roster.windowFrame, CallFrame(x: 0, y: 118, width: 3440, height: 1322))
    }

    // MARK: Titles

    func testTitleGivesTheNameOfAPersonalButton() {
        XCTAssertEqual(MeetRosterParser.name(fromTitle: "More options for Ines Duarte"), "Ines Duarte")
        XCTAssertEqual(MeetRosterParser.name(fromTitle: "Pin Ines Duarte to your main screen"), "Ines Duarte")
        XCTAssertNil(MeetRosterParser.name(fromTitle: "Mute Ines Duarte's microphone"))
        XCTAssertNil(MeetRosterParser.name(fromTitle: "Reframe"))
        XCTAssertNil(MeetRosterParser.name(fromTitle: "More options for "))
        XCTAssertNil(MeetRosterParser.name(fromTitle: "Pin  to your main screen"))
    }

    func testOnlyTheMeetCallWindowIsRead() {
        XCTAssertTrue(MeetRosterParser.isCallWindowTitle("Meet - abc-defg-hij - Google Chrome"))
        XCTAssertFalse(MeetRosterParser.isCallWindowTitle("Meeting notes - Google Docs"))
        XCTAssertFalse(MeetRosterParser.isCallWindowTitle("Inbox - Google Chrome"))
    }

    func testTitleWinsOverTheLabel() throws {
        let dump = MeetFixtures.gridInesMarked.replacingOccurrences(of: "Value=Ines Duarte", with: "Value=Somebody Else")
        XCTAssertEqual(try XCTUnwrap(read(dump)).activeSpeaker, "Ines Duarte")
    }

    // MARK: Fail closed (S4)

    func testNoMarkedTileNamesNoOne() throws {
        let dump = MeetFixtures.gridInesMarked.replacingOccurrences(of: speaking, with: "kssRenamed")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    func testTwoMarkedTilesNameNoOne() throws {
        let dump = MeetFixtures.gridInesMarked.replacingOccurrences(of: "DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(612",
                                                                   with: "DOMClassList=dkjMxf \(speaking) iPFm3e MVbbRb tSl2vc | Position=(612")
        XCTAssertNil(try XCTUnwrap(read(dump)).activeSpeaker)
    }

    func testARenamedTileClassIsNotAPage() {
        XCTAssertNil(read(MeetFixtures.gridInesMarked.replacingOccurrences(of: MeetRosterParser.MeetClasses.tile, with: "dkjRenamed")))
    }

    func testTileWithNoReadableNameMakesTheReadNil() {
        let dump = MeetFixtures.gridLabelsOnly.replacingOccurrences(of: "Value=Tomas Berg", with: "Value=")
        XCTAssertNil(read(dump))
    }

    func testTileWithTwoTextsMakesTheReadNil() {
        let dump = MeetFixtures.gridLabelsOnly.replacingOccurrences(
            of: "Role=AXStaticText | Position=(628,1249) | Size=47x21 | Value=Tomas Berg",
            with: "Role=AXStaticText | Value=Tomas Berg\n                              Role=AXStaticText | Value=Presenting")
        XCTAssertNil(read(dump))
    }

    func testTitlesThatNameTwoPeopleMakeTheReadNil() {
        let dump = MeetFixtures.gridInesMarked.replacingOccurrences(of: "Title=Pin Ines Duarte to your main screen", with: "Title=Pin Tomas Berg to your main screen")
        XCTAssertNil(read(dump))
    }

    func testNoTileOfTheUserMakesTheReadNil() {
        // Without the camera marker, the grid cannot say which tile is the user's.
        XCTAssertNil(read(MeetFixtures.gridInesMarked.replacingOccurrences(of: MeetRosterParser.MeetClasses.selfView, with: "other")))
    }

    func testTwoNamesForTheUserMakeTheReadNil() {
        XCTAssertNotNil(read(MeetFixtures.oneRemoteMarked))
        let both = MeetFixtures.gridInesMarked
            .replacingOccurrences(of: "DOMClassList=ZY8hPc iPFm3e | Position=(612", with: "DOMClassList=ZY8hPc iPFm3e \(MeetRosterParser.MeetClasses.selfView) | Position=(612")
        XCTAssertNil(read(both))
    }

    func testPageWithoutTilesOrOtherThanMeetIsNotARoster() {
        XCTAssertNil(MeetRosterParser.parse(windows: []))
        XCTAssertNil(read(MeetFixtures.gridInesMarked.replacingOccurrences(of: "Title=Meet - abc-defg-hij", with: "Title=Inbox")))
        XCTAssertNil(MeetRosterParser.parse(windows: MeetFixtures.pages(MeetFixtures.gridInesMarked) + MeetFixtures.pages(MeetFixtures.gridTomasMarked)))
    }

    func testNamesFromOutsideATileAreNeverUsed() throws {
        // The People panel repeats every name. A text there must not rename or add a tile.
        let dump = MeetFixtures.gridInesMarked + "\n  Role=AXGroup | DOMClassList=panel\n    Role=AXStaticText | Value=Extra Person\n"
        let roster = try XCTUnwrap(read(dump))
        XCTAssertEqual(Set(roster.tiles.map(\.name)), ["Ines Duarte", "Tomas Berg", "Mara Lindqvist"])
    }

    // MARK: With the shared matcher (S1 to S4)

    private func voice(_ id: Int, name: String? = nil, personId: String? = nil) -> MeetingSpeaker {
        MeetingSpeaker(id: id, centroid: [Float(id)], seconds: 30, name: name, personId: personId)
    }

    /// One read a second of the saved pages, in the order given, 10 seconds each.
    private func timeline(_ dumps: [String]) -> SpeakerTimeline {
        var timeline = SpeakerTimeline()
        for (index, dump) in dumps.enumerated() {
            for second in 0..<10 { timeline.record(at: TimeInterval(index * 10 + second), speaker: read(dump)?.activeSpeaker) }
        }
        return timeline
    }

    func testAnUnknownVoiceInAOneRemoteCallGetsTheNameMeetShowed() {
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.nameFromCall(turns: [1: [0...9]], timeline: timeline([MeetFixtures.oneRemoteMarked]))
        XCTAssertEqual(table.speaker(1)?.name, "Ines Duarte")
    }

    func testSeveralUnknownVoicesSpeakingInTurnEachGetTheirName() {
        let line = timeline([MeetFixtures.gridInesMarked, MeetFixtures.gridTomasMarked, MeetFixtures.gridLabelsOnly, MeetFixtures.gridTomasMarked])
        var table = MeetingSpeakerTable(speakers: [voice(1), voice(2)])
        table.nameFromCall(turns: [1: [0...9, 20...29], 2: [10...19, 30...39]], timeline: line)
        XCTAssertEqual(table.speakers.map(\.name), ["Ines Duarte", "Tomas Berg"])
    }

    func testTheMarkerOnDuringSilenceIsUsedOnlyAtTheTimesOfAVoice() {
        // Ines is marked for the first 20 seconds, Tomas for the next 10. The voice speaks only in the last 10.
        let line = timeline([MeetFixtures.gridInesMarked, MeetFixtures.gridInesMarked, MeetFixtures.gridTomasMarked])
        var table = MeetingSpeakerTable(speakers: [voice(1)])
        table.nameFromCall(turns: [1: [20...29]], timeline: line)
        XCTAssertEqual(table.speaker(1)?.name, "Tomas Berg")
    }

    func testAVoiceWithAStoredVoiceprintKeepsItsName() {
        var table = MeetingSpeakerTable(speakers: [voice(1, name: "Anna Weiss", personId: "p1")])
        table.nameFromCall(turns: [1: [0...9]], timeline: timeline([MeetFixtures.gridInesMarked]))
        XCTAssertEqual(table.speaker(1)?.name, "Anna Weiss")
    }

    func testAnUnreadablePageOrNoMarkedTileLeavesTheVoiceUnnamed() {
        let unmarked = MeetFixtures.gridInesMarked.replacingOccurrences(of: speaking, with: "kssRenamed")
        let unreadable = MeetFixtures.gridInesMarked.replacingOccurrences(of: "Title=Meet - abc-defg-hij", with: "Title=Inbox")
        for dump in [unmarked, unreadable, MeetFixtures.gridLocalMarked] {
            var table = MeetingSpeakerTable(speakers: [voice(1)])
            table.nameFromCall(turns: [1: [0...9]], timeline: timeline([dump]))
            XCTAssertNil(table.speaker(1)?.name)
            XCTAssertTrue(table.speaker(1)?.needsName ?? false)
        }
    }
}
