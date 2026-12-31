import XCTest
import IronPetKit
@testable import IronPetCore

final class ModelsPageTests: XCTestCase {
    private func group(_ groups: [ModelsPageGroup], _ group: ModelGroup) -> ModelsPageGroup { groups.first { $0.group == group }! }
    private func row(_ groups: [ModelsPageGroup], _ id: String) -> ModelsPageRow { groups.flatMap(\.rows).first { $0.id == id }! }

    private func onDevice(_ model: SpeechModelID = .parakeetUltra, tts: SpeechModelID = .kokoro) -> Config {
        var config = Config()
        config.voice.provider = .onDevice
        config.voice.transcriptionModel = model
        config.speech.onDeviceModel = tts
        return config
    }

    /// S1
    func testSpeechToTextRowsWhenNothingIsDownloaded() {
        let groups = ModelsPage.groups(states: [:], config: onDevice(), desktopOnDevice: true)
        let stt = group(groups, .speechToText)
        XCTAssertEqual(stt.rows.map(\.name), ["Parakeet TDT 0.6B v3", "Whisper Large v3 Turbo", "Whisper Large v3"])
        for row in stt.rows {
            XCTAssertEqual(row.state, .notDownloaded)
            XCTAssertEqual(row.stateText, "Not downloaded")
            XCTAssertEqual(row.runsOn, "Runs on this Mac")
            XCTAssertEqual(row.actions.first, .download)
            XCTAssertGreaterThan(row.sizeBytes, 0)
            XCTAssertEqual(row.memoryText, "not rated")
        }
        XCTAssertEqual(stt.rows[0].sizeBytes, 480_000_000)
        XCTAssertEqual(stt.rows[0].model.speedLevel, .four)
        XCTAssertNil(stt.rows[1].model.speedLevel, "Whisper has no published speed")
        XCTAssertEqual(stt.rows[1].model.rating(for: "en"), AccuracyGrade.grade(wer: 7.83).map(LanguageRating.grade))
    }

    /// The Mac footer says what needs Parakeet and that voice input uses the chosen model. The server footer keeps to the helper's models.
    func testTheSpeechToTextFooterNamesWhatNeedsParakeet() {
        let footer = ModelGroup.speechToText.footer
        XCTAssertTrue(footer.contains("uses the speech-to-text model you chose"), footer)
        XCTAssertTrue(footer.contains("works without Parakeet"), footer)
        XCTAssertTrue(footer.contains("The wake word, the desktop agent and live text need Parakeet"), footer)
        XCTAssertFalse(ModelGroup.speechToText.hostFooter.contains("wake"))
        XCTAssertEqual(group(ModelsPage.groups(states: [:], config: onDevice(), desktopOnDevice: true), .speechToText).footer, footer)
    }

    /// S2
    func testThereAreThreeGroupsInOrderAndNoModelTwice() {
        let groups = ModelsPage.groups(states: [:], config: Config(), desktopOnDevice: false)
        XCTAssertEqual(groups.map(\.group), [.speechToText, .textToSpeech, .speakerLabels])
        XCTAssertEqual(groups.map(\.title), ["Speech to text", "Text to speech", "Speaker labels"])
        XCTAssertEqual(group(groups, .textToSpeech).rows.map(\.name), ["Kokoro 82M", "Supertonic-3"])
        XCTAssertEqual(group(groups, .speakerLabels).rows.map(\.sizeBytes), [21_000_000])
        let ids = groups.flatMap(\.rows).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    /// S3
    func testADownloadingRowShowsItsFractionAndCancel() {
        let groups = ModelsPage.groups(states: [ModelsPage.whisperTurbo: .downloading(fraction: 0.4)], config: onDevice(), desktopOnDevice: false)
        let row = row(groups, ModelsPage.whisperTurbo)
        XCTAssertEqual(row.state, .downloading(fraction: 0.4))
        XCTAssertEqual(row.fraction, 0.4)
        XCTAssertEqual(row.actions, [.cancel])
    }

    /// S5
    func testInUseLinesOnThisMac() {
        let states: [String: ModelsPageState] = [ModelsPage.whisperTurbo: .ready, ModelsPage.parakeet: .ready]
        let groups = ModelsPage.groups(states: states, config: onDevice(.whisperTurbo), desktopOnDevice: false)
        XCTAssertEqual(row(groups, ModelsPage.whisperTurbo).inUseText, "In use: dictation, voice notes, voice mode, meetings")
        XCTAssertEqual(row(groups, ModelsPage.parakeet).inUseText, "In use: wake word")
        XCTAssertNil(row(groups, ModelsPage.whisperLargeV3).inUseText)
        let withDesktop = ModelsPage.groups(states: states, config: onDevice(.whisperTurbo), desktopOnDevice: true)
        XCTAssertEqual(row(withDesktop, ModelsPage.parakeet).inUseText, "In use: wake word, desktop agent")
        XCTAssertEqual(row(groups, ModelsPage.kokoro).inUseText, "In use: spoken replies")
    }

    /// S6
    func testSpeechServerIsTheInUseLineAndNoOnDeviceRowServesVoice() {
        var config = Config()
        config.voice.provider = .server
        config.voice.baseUrl = "http://localhost:8000/v1"
        let groups = ModelsPage.groups(states: [ModelsPage.kokoro: .ready], config: config, desktopOnDevice: false)
        XCTAssertEqual(group(groups, .speechToText).inUseText, "In use: the speech server at http://localhost:8000/v1")
        XCTAssertEqual(group(groups, .textToSpeech).inUseText, "In use: the speech server at http://localhost:8000/v1")
        XCTAssertNil(group(groups, .speakerLabels).inUseText)
        for row in groups.flatMap(\.rows) {
            XCTAssertFalse(row.uses.contains(.speechToText))
            XCTAssertFalse(row.uses.contains(.spokenReplies))
        }
    }

    /// S7
    func testDeleteAsksOnlyWhenTheModelIsInUse() {
        let states: [String: ModelsPageState] = [ModelsPage.kokoro: .ready, ModelsPage.supertonic: .ready]
        let groups = ModelsPage.groups(states: states, config: onDevice(), desktopOnDevice: false)
        XCTAssertTrue(ModelsPage.deleteConfirmation(row: row(groups, ModelsPage.kokoro))!.contains("spoken replies"))
        XCTAssertNil(ModelsPage.deleteConfirmation(row: row(groups, ModelsPage.supertonic)))
        let parakeet = ModelsPage.deleteConfirmation(row: row(ModelsPage.groups(states: [ModelsPage.parakeet: .ready], config: onDevice(), desktopOnDevice: true), ModelsPage.parakeet))!
        for use in ["dictation", "wake word", "desktop agent"] { XCTAssertTrue(parakeet.contains(use), use) }
    }

    func testUseForThisIsOfferedOnlyForAReadyModelThatIsNotChosen() {
        let states: [String: ModelsPageState] = [ModelsPage.parakeet: .ready, ModelsPage.whisperTurbo: .ready]
        let groups = ModelsPage.groups(states: states, config: onDevice(.whisperTurbo), desktopOnDevice: false)
        XCTAssertEqual(row(groups, ModelsPage.parakeet).actions, [.use, .delete])
        XCTAssertEqual(row(groups, ModelsPage.whisperTurbo).actions, [.delete])
        XCTAssertEqual(row(groups, ModelsPage.whisperLargeV3).actions, [.download])
    }

    /// S8, the status function.
    func testPickerStatus() {
        XCTAssertNil(ModelsPage.pickerStatus(purpose: .speechToText, chosenName: "X", state: .ready))
        XCTAssertEqual(ModelsPage.pickerStatus(purpose: .speechToText, chosenName: "X", state: .notDownloaded),
                       "No speech-to-text model set. Download one or pick another in Models.")
        XCTAssertEqual(ModelsPage.pickerStatus(purpose: .spokenReplies, chosenName: "X", state: .notDownloaded),
                       "No text-to-speech model set. Download one or pick another in Models.")
    }
}
