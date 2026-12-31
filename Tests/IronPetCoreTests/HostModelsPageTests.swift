import XCTest
import IronPetKit
@testable import IronPetCore

/// Settings, Models on a Windows or Linux server lists the models `ironpet-speech` runs. The Mac and the iPhone lists stay as they were.
final class HostModelsPageTests: XCTestCase {
    private func hostGroups(states: [String: ModelsPageState] = [:], config: Config = Config()) -> [ModelsPageGroup] {
        ModelsPage.groups(states: states, config: config, desktopOnDevice: false, catalog: .windowsLinux)
    }

    func testTheHostListsSmallLargeSupertonicAndSpeakers() {
        let groups = hostGroups()
        XCTAssertEqual(groups.map(\.group), [.speechToText, .textToSpeech, .speakerLabels])
        XCTAssertEqual(groups[0].rows.map(\.id), ["whisperSmall", "whisper"])
        XCTAssertEqual(groups[0].rows.map(\.name), ["Whisper Small", "Whisper Large v3 Turbo"])
        XCTAssertEqual(groups[1].rows.map(\.id), ["supertonic"])
        XCTAssertEqual(groups[2].rows.map(\.id), ["speakers"])
        for row in groups.flatMap(\.rows) {
            XCTAssertEqual(row.runsOn, "Runs on this computer")
            XCTAssertEqual(row.actions.first, .download)
            XCTAssertGreaterThan(row.sizeBytes, 0)
        }
    }

    @MainActor func testTheUseButtonSaysWhatItIsFor() async {
        let mac = ModelsPage.groups(states: [:], config: Config(), desktopOnDevice: true)
        XCTAssertEqual(mac.map(\.useTooltip), ["Use for dictation, voice notes, voice mode and meetings", "Use for spoken replies", "Use for speaker labels"])
        let host = hostGroups()
        XCTAssertEqual(host[0].useTooltip, "Use for dictation, voice notes, voice mode, meetings and the desktop agent", "a Windows or Linux server also names the desktop agent")
        XCTAssertEqual(host[1].useTooltip, "Use for spoken replies")
        XCTAssertEqual(RemoteDesktopHost.modelsJSON(groups: host, supported: true, message: "", preparing: false)["groups"].flatMap { $0 as? [[String: Any]] }?.first?["use_tooltip"] as? String,
                       host[0].useTooltip)
    }

    func testNoHostModelDescriptionSinglesOutALanguage() {
        for row in hostGroups().flatMap(\.rows) {
            XCTAssertFalse(row.detail.contains(", including"), row.detail)
        }
    }

    func testTheHostFootersDoNotMentionTheWakeWordOrTheMac() {
        for group in hostGroups() {
            XCTAssertFalse(group.footer.localizedCaseInsensitiveContains("wake"), group.footer)
            XCTAssertFalse(group.footer.contains("Mac"), group.footer)
        }
        XCTAssertTrue(hostGroups()[1].footer.contains("OpenRAIL-M"))
    }

    func testTheChosenModelIsMarkedAndAReadyOneCanBeChosen() {
        var config = Config()
        config.voice.provider = .onDevice
        config.voice.transcriptionModel = .whisperSmall
        let groups = hostGroups(states: ["whisperSmall": .ready, "whisper": .ready], config: config)
        let small = groups[0].rows[0], large = groups[0].rows[1]
        XCTAssertTrue(small.isChosen)
        XCTAssertFalse(large.isChosen)
        XCTAssertEqual(small.actions, [.delete])
        XCTAssertEqual(large.actions, [.use, .delete])
    }

    /// S-mac: nothing about Whisper Small reaches the Mac or the iPhone.
    func testTheMacListHasNoWhisperSmall() {
        let groups = ModelsPage.groups(states: [:], config: Config(), desktopOnDevice: true)
        XCTAssertEqual(groups.flatMap(\.rows).map(\.id), ["transcription", "whisper", "whisperLargeV3", "speech", "supertonic", "speakers"])
        XCTAssertEqual(groups.map(\.footer), groups.map(\.group.footer))
        XCTAssertFalse(SpeechModelCatalog.all.contains { $0.id == SpeechModelID.whisperSmall })
        XCTAssertEqual(SpeechModelCatalog.all.map(\.id), SpeechModelCatalog.all.map(\.id).filter { $0 != .whisperSmall })
    }
}
