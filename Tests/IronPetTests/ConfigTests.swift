import XCTest
@testable import IronPet
@testable import IronPetCore

final class ConfigTests: XCTestCase {
    private var file: URL!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("config.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    private func write(_ json: String) throws {
        try json.write(to: file, atomically: true, encoding: .utf8)
    }

    func testMissingFileGivesDefaults() {
        let (config, error) = Config.load(from: file)
        XCTAssertEqual(config, Config())
        XCTAssertNil(error)
    }

    func testDefaultsAreConservative() {
        let config = Config()
        XCTAssertFalse(config.integrations.githubAlerts)
        XCTAssertFalse(config.integrations.shareMCPSignIns)
        XCTAssertFalse(config.integrations.cursorHooks)
        XCTAssertFalse(config.integrations.claudeHooks)
    }

    func testDesktopControlIsOffByDefaultAndReadsItsSwitch() throws {
        XCTAssertFalse(Config().desktopControl.enabled)
        try write(#"{"desktopControl":{"enabled":true}}"#)
        XCTAssertTrue(Config.load(from: file).config.desktopControl.enabled)
    }

    func testDesktopWakePhraseIsOffByDefaultAndAnOldFileLoadsWithoutIt() throws {
        XCTAssertFalse(Config().desktopControl.wakeWord)
        try write(#"{"desktopControl":{"enabled":true,"companion":"star"}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertFalse(config.desktopControl.wakeWord)
        XCTAssertEqual(config.desktopControl.companion, .star)
        try write(#"{"desktopControl":{"wakeWord":true}}"#)
        XCTAssertTrue(Config.load(from: file).config.desktopControl.wakeWord)
    }

    func testScreenCaptureIsOffByDefaultWithTheScreenshotFallbackOffAndSevenDaysOfHistory() throws {
        let defaults = Config().screenCapture
        XCTAssertFalse(defaults.enabled)
        XCTAssertFalse(defaults.ocr)
        XCTAssertEqual(defaults.retentionDays, 30)
        XCTAssertTrue(defaults.excludedApps.isEmpty)
        try write(#"{"screenCapture":{"enabled":true,"ocr":true,"retentionDays":9999}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertTrue(config.screenCapture.enabled)
        XCTAssertTrue(config.screenCapture.ocr)
        XCTAssertEqual(config.screenCapture.retentionDays, 365, "clamped")
    }

    func testKeysOfTheOldCapturePipelineAreIgnoredAndDroppedOnTheNextSave() throws {
        try write(#"{"screenCapture":{"enabled":true,"delayMinutes":3,"agent":"claude","sendApps":["a"],"decision":{"secretThreshold":0.2}}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertTrue(config.screenCapture.enabled)
        let saved = String(decoding: try JSONEncoder().encode(config.screenCapture), as: UTF8.self)
        for key in ["delayMinutes", "agent", "sendApps", "decision"] { XCTAssertFalse(saved.contains(key), key) }
    }

    func testPartialFileIsLaidOverDefaults() throws {
        try write(#"{"pet":{"name":"Mochi"},"reminders":{"water":{"minutes":30}}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertEqual(config.pet.name, "Mochi")
        XCTAssertEqual(config.reminders.water.minutes, 30)
        XCTAssertTrue(config.reminders.water.enabled, "missing nested keys keep their defaults")
        XCTAssertEqual(config.reminders.eyes.minutes, 20)
        XCTAssertEqual(config.hotkeys, Config.Hotkeys())
    }

    func testBadValuesAreClamped() throws {
        try write(#"{"pet":{"name":"   "},"reminders":{"eyes":{"minutes":0},"snoozeMinutes":-3}}"#)
        let config = Config.load(from: file).config
        XCTAssertEqual(config.pet.name, "Ghost")
        XCTAssertEqual(config.reminders.eyes.minutes, 1)
        XCTAssertEqual(config.reminders.snoozeMinutes, 1)
    }

    func testWrongTypeFallsBackToDefaultsWithError() throws {
        try write(#"{"reminders":{"paused":"yes"}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertEqual(config, Config())
        XCTAssertTrue(error?.contains("reminders.paused") == true, error ?? "no error")
    }

    func testTimingAndAutomationValuesFromTheOldLayoutStillLoad() throws {
        try write(#"{"reminders":{"paused":true,"idleResetMinutes":15,"snoozeMinutes":25},"automations":{"autoApprove":true,"autoFix":false,"logRetentionDays":30}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertEqual(config.reminders.idleResetMinutes, 15)
        XCTAssertEqual(config.reminders.snoozeMinutes, 25)
        XCTAssertTrue(config.automations.autoApprove)
        XCTAssertFalse(config.automations.autoFix)
        XCTAssertEqual(config.automations.logRetentionDays, 30)
    }

    func testWritingStyleFollowsPromptsAndAutomationsComesBeforeIntegrations() {
        let tags = SettingsView.pages.map(\.tag)
        let at = tags.firstIndex(of: "automations")
        XCTAssertEqual(tags.firstIndex(of: "writing"), tags.firstIndex(of: "prompts").map { $0 + 1 })
        XCTAssertEqual(at, tags.firstIndex(of: "writing").map { $0 + 1 })
        XCTAssertEqual(at.map { tags[$0 + 1] }, "integrations")
    }

    func testInvalidJSONFallsBackToDefaultsWithError() throws {
        try write("not json")
        let (config, error) = Config.load(from: file)
        XCTAssertEqual(config, Config())
        XCTAssertNotNil(error)
    }

    func testNullAndUnknownKeysAreAccepted() throws {
        try write(#"{"pet":{"sprite":null},"somethingNew":1}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertNil(config.pet.sprite)
    }

    func testSaveRoundTrips() throws {
        var config = Config()
        config.pet.sprite = "~/pets/sheet.png"
        config.hotkeys.captureRegion = ""
        config.integrations.cursorHooks = true
        try config.save(to: file)
        XCTAssertEqual(Config.load(from: file).config, config)
    }

    func testPasteLimitsDefaultAndAreClamped() throws {
        XCTAssertEqual(Config().chat.pasteAttachmentChars, 4_000)
        XCTAssertEqual(Config().chat.pasteAttachmentLines, 60)
        try write(#"{"chat":{"pasteAttachmentChars":10,"pasteAttachmentLines":99999}}"#)
        var (config, _) = Config.load(from: file)
        XCTAssertEqual(config.chat.pasteAttachmentChars, 500)
        XCTAssertEqual(config.chat.pasteAttachmentLines, 2_000)
        try write(#"{"chat":{"pasteAttachmentChars":1000000,"pasteAttachmentLines":1}}"#)
        (config, _) = Config.load(from: file)
        XCTAssertEqual(config.chat.pasteAttachmentChars, 100_000)
        XCTAssertEqual(config.chat.pasteAttachmentLines, 10)
        try write(#"{"chat":{"pasteAttachmentChars":1500}}"#)
        (config, _) = Config.load(from: file)
        XCTAssertEqual(config.chat.pasteAttachmentChars, 1_500)
        XCTAssertEqual(config.chat.pasteAttachmentLines, 60)
    }

    func testOldConfigWithoutVoiceKeysKeepsVoiceOff() throws {
        try write(#"{"pet":{"name":"Mochi"},"hotkeys":{"chat":"cmd+opt+h"}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertEqual(config.voice, Config.Voice())
        XCTAssertFalse(config.voice.enabled)
        XCTAssertEqual(config.voice.baseUrl, "http://localhost:8000/v1")
        XCTAssertEqual(config.hotkeys.voice, "cmd+opt+v")
    }

    func testOldConfigWithoutMeetingKeysKeepsMeetingsOff() throws {
        try write(#"{"voice":{"enabled":true},"hotkeys":{"chat":"cmd+opt+x"}}"#)
        let config = Config.load(from: file).config
        XCTAssertEqual(config.meetings, Config.Meetings())
        XCTAssertFalse(config.meetings.enabled)
        XCTAssertEqual(config.meetings.summaryAgent, "claude")
        XCTAssertTrue(config.meetings.autoSummary)
        XCTAssertEqual(config.hotkeys.meeting, "")
    }

    func testMeetingKeysRoundTrip() throws {
        var config = Config()
        config.meetings = Config.Meetings(enabled: true, lastApp: "us.zoom.xos", summaryAgent: "cursor",
                                          summaryModel: "gpt-5", autoSummary: false)
        config.hotkeys.meeting = "cmd+opt+m"
        try config.save(to: file)
        XCTAssertEqual(Config.load(from: file).config, config)
    }

    func testBlankSummaryModelMeansDefault() throws {
        try write(#"{"meetings":{"summaryModel":"  "}}"#)
        XCTAssertNil(Config.load(from: file).config.meetings.summaryModel)
    }

    func testMemoryLearnsByDefaultWithEachChatsOwnAgentEveryHour() throws {
        let memory = Config().memory
        XCTAssertTrue(memory.reflect)
        XCTAssertNil(memory.reflectAgent, "nil is the chat's own agent")
        XCTAssertNil(memory.reflectModel, "nil is the agent's cheap model")
        XCTAssertEqual(memory.digestMinutes, 60)
        XCTAssertFalse(memory.learnFromScreen, "the screen is off until the user turns it on")
        try write(#"{"pet":{"name":"Ghost"}}"#)
        XCTAssertEqual(Config.load(from: file).config.memory, memory, "an old file without the key gets the defaults")
    }

    func testPartialMemoryKeepsOtherDefaults() throws {
        try write(#"{"memory":{"reflect":false}}"#)
        let memory = Config.load(from: file).config.memory
        XCTAssertFalse(memory.reflect)
        XCTAssertNil(memory.reflectAgent)
        XCTAssertNil(memory.reflectModel)
    }

    func testTheReaderIsTheAgentThatHadTheTextWithItsCheapModel() {
        var memory = Config.Memory()
        XCTAssertEqual(memory.reader(for: "claude")?.agent, "claude")
        XCTAssertEqual(memory.reader(for: "claude")?.model, "haiku")
        XCTAssertEqual(memory.reader(for: "cursor")?.agent, "cursor")
        XCTAssertNil(memory.reader(for: "cursor")?.model, "an agent without a clearly cheap model uses its default")
        memory.reflectAgent = "claude"
        XCTAssertNil(memory.reader(for: "cursor"), "a picked agent never reads another agent's text")
        XCTAssertEqual(memory.reader(for: "claude")?.model, "haiku")
        memory.reflectModel = "sonnet"
        XCTAssertEqual(memory.reader(for: "claude")?.model, "sonnet")
    }

    func testReplyDraftSettingsRoundTripAndBlankValuesMeanDefaults() throws {
        XCTAssertNil(Config().replyDraft.agent, "S1: no setting is the active chat agent")
        XCTAssertNil(Config().replyDraft.model, "S1: no setting is the cheap model")
        var config = Config()
        config.replyDraft.model = "sonnet"
        try config.save(to: file)
        XCTAssertEqual(Config.load(from: file).config.replyDraft.model, "sonnet", "S2: the model survives a restart")
        try write(#"{"replyDraft":{"model":"opus"}}"#)
        XCTAssertEqual(Config.load(from: file).config.replyDraft.model, "opus", "S3")
        try write(#"{"replyDraft":{"agent":" ","model":"  "}}"#)
        let blank = Config.load(from: file).config.replyDraft
        XCTAssertNil(blank.agent)
        XCTAssertNil(blank.model)
        try write(#"{"replyDraft":{"agent":"no-such-agent","model":"no-such-model"}}"#)
        let unknown = Config.load(from: file)
        XCTAssertNil(unknown.error, "an unknown agent or model never makes the file invalid")
        XCTAssertEqual(unknown.config.replyDraft.agent, "no-such-agent", "kept like memory.reflectAgent; the draft names Settings when it runs")
    }

    func testMemoryDigestIntervalIsClampedAndBlankValuesMeanDefaults() throws {
        try write(#"{"memory":{"digestMinutes":0,"reflectModel":"  ","reflectAgent":" "}}"#)
        var memory = Config.load(from: file).config.memory
        XCTAssertEqual(memory.digestMinutes, 15)
        XCTAssertNil(memory.reflectModel, "a blank model is the agent's cheap default")
        XCTAssertNil(memory.reflectAgent, "a blank agent is the chat's own")
        try write(#"{"memory":{"digestMinutes":10000,"reflectModel":"sonnet"}}"#)
        memory = Config.load(from: file).config.memory
        XCTAssertEqual(memory.digestMinutes, 1_440)
        XCTAssertNil(memory.reflectModel, "a model without a picked agent means nothing")
        try write(#"{"memory":{"reflectAgent":"claude","reflectModel":"sonnet"}}"#)
        memory = Config.load(from: file).config.memory
        XCTAssertEqual(memory.reflectAgent, "claude")
        XCTAssertEqual(memory.reflectModel, "sonnet")
    }

    func testInboxDefaults() {
        XCTAssertTrue(Config().tasks.meetingSuggestions)
    }

    /// S12: the "Add from meetings" switch is the old meeting suggestions setting. The other two switches keep their state.
    func testAddFromMeetingsKeepsTheOldMeetingSuggestionsStateAndTheOtherSwitchesStay() throws {
        try write(#"{"tasks":{"inboxScan":true,"inboxScanScreen":false}}"#)
        var tasks = Config.load(from: file).config.tasks
        XCTAssertTrue(tasks.meetingSuggestions, "a file from before the switch has meetings on")
        XCTAssertTrue(tasks.inboxScan)
        XCTAssertFalse(tasks.inboxScanScreen)
        try write(#"{"tasks":{"meetingSuggestions":false,"inboxScan":false,"inboxScanScreen":true}}"#)
        tasks = Config.load(from: file).config.tasks
        XCTAssertFalse(tasks.meetingSuggestions)
        XCTAssertFalse(tasks.inboxScan)
        XCTAssertTrue(tasks.inboxScanScreen)
    }

    func testMeetingSuggestionBubblesAreOnByDefaultAndForAnOldFile() throws {
        XCTAssertTrue(Config().tasks.meetingSuggestionBubbles)
        try write(#"{"tasks":{"meetingSuggestions":false}}"#)
        XCTAssertTrue(Config.load(from: file).config.tasks.meetingSuggestionBubbles)
        try write(#"{"tasks":{"meetingSuggestionBubbles":false}}"#)
        let tasks = Config.load(from: file).config.tasks
        XCTAssertFalse(tasks.meetingSuggestionBubbles)
        XCTAssertTrue(tasks.meetingSuggestions, "the work stays on")
    }

    func testTheInboxScanIsOffByDefaultAndTheRetiredScanKeysDoNotTurnItOn() throws {
        let tasks = Config().tasks
        XCTAssertFalse(tasks.inboxScan)
        XCTAssertFalse(tasks.inboxScanScreen)
        XCTAssertTrue(tasks.inboxScanBubbles)
        XCTAssertEqual(tasks.inboxScanMinutes, 30)
        try write(#"{"tasks":{"scan":true,"scanMinutes":5}}"#)
        let old = Config.load(from: file).config.tasks
        XCTAssertFalse(old.inboxScan, "the old task scan's keys mean nothing now")
        XCTAssertEqual(old.inboxScanMinutes, 30)
        try write(#"{"tasks":{"inboxScan":true,"inboxScanMinutes":60,"inboxScanScreen":true,"inboxScanBubbles":false}}"#)
        let set = Config.load(from: file).config.tasks
        XCTAssertTrue(set.inboxScan)
        XCTAssertEqual(set.inboxScanMinutes, 60)
        XCTAssertTrue(set.inboxScanScreen)
        XCTAssertFalse(set.inboxScanBubbles)
    }

    func testTheInboxReviewIsOffByDefaultHourlyAndClamped() throws {
        XCTAssertFalse(Config().tasks.inboxReview)
        XCTAssertEqual(Config().tasks.inboxReviewMinutes, 60)
        try write(#"{"tasks":{"inboxScan":true}}"#)
        XCTAssertFalse(Config.load(from: file).config.tasks.inboxReview, "an old file leaves the review off")
        try write(#"{"tasks":{"inboxReview":true,"inboxReviewMinutes":120}}"#)
        let set = Config.load(from: file).config.tasks
        XCTAssertTrue(set.inboxReview)
        XCTAssertEqual(set.inboxReviewMinutes, 120)
        try write(#"{"tasks":{"inboxReviewMinutes":1}}"#)
        XCTAssertEqual(Config.load(from: file).config.tasks.inboxReviewMinutes, 15)
        try write(#"{"tasks":{"inboxReviewMinutes":99999}}"#)
        XCTAssertEqual(Config.load(from: file).config.tasks.inboxReviewMinutes, 1_440)
    }

    func testTheInboxScanIntervalIsClamped() throws {
        try write(#"{"tasks":{"inboxScanMinutes":0}}"#)
        XCTAssertEqual(Config.load(from: file).config.tasks.inboxScanMinutes, 5)
        try write(#"{"tasks":{"inboxScanMinutes":99999}}"#)
        XCTAssertEqual(Config.load(from: file).config.tasks.inboxScanMinutes, 1_440)
    }

    func testRetiredTaskKeysInAnOldFileAreIgnored() throws {
        try write(#"{"tasks":{"dueReminders":false,"keepDoneDays":9,"scan":false,"scanMinutes":60,"meetingSuggestions":false}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertFalse(config.tasks.meetingSuggestions)
    }

    func testWelcomeBackIsOnByDefaultAndForOldFiles() throws {
        XCTAssertTrue(Config().welcomeBack.enabled)
        try write(#"{"tasks":{"meetingSuggestions":false}}"#)
        XCTAssertTrue(Config.load(from: file).config.welcomeBack.enabled)
    }

    func testWelcomeBackCanBeTurnedOff() throws {
        try write(#"{"welcomeBack":{"enabled":false}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertFalse(config.welcomeBack.enabled)
        XCTAssertEqual(config.reminders, Config.Reminders())
    }

    func testJobsRunThreeAtOnceAndAreClamped() throws {
        XCTAssertEqual(Config().jobs.maxRunning, 3)
        try write(#"{"jobs":{"maxRunning":0}}"#)
        XCTAssertEqual(Config.load(from: file).config.jobs.maxRunning, 1)
        try write(#"{"jobs":{"maxRunning":40}}"#)
        XCTAssertEqual(Config.load(from: file).config.jobs.maxRunning, 5)
    }

    func testSpokenMessageDefaultsAndClamping() throws {
        let defaults = Config()
        XCTAssertEqual(defaults.hotkeys.voiceMode, "ctrl+shift+v")
        XCTAssertEqual(defaults.voiceMode.silenceSeconds, 20)
        XCTAssertEqual(defaults.voiceMode.endPauseSeconds, 2.5)
        try write(#"{"voiceMode":{"endPauseSeconds":0}}"#)
        XCTAssertEqual(Config.load(from: file).config.voiceMode.endPauseSeconds, Config.VoiceMode.endPauseRange.lowerBound)
        try write(#"{"voiceMode":{"endPauseSeconds":99}}"#)
        XCTAssertEqual(Config.load(from: file).config.voiceMode.endPauseSeconds, Config.VoiceMode.endPauseRange.upperBound)
        XCTAssertTrue(defaults.voiceMode.speakJobUpdates)
        XCTAssertFalse(defaults.voiceMode.wakeWord)
        try write(#"{"voiceMode":{"silenceSeconds":1}}"#)
        XCTAssertEqual(Config.load(from: file).config.voiceMode.silenceSeconds, Config.VoiceMode.silenceRange.lowerBound)
        try write(#"{"voiceMode":{"silenceSeconds":900,"speakJobUpdates":false}}"#)
        let mode = Config.load(from: file).config.voiceMode
        XCTAssertEqual(mode.silenceSeconds, Config.VoiceMode.silenceRange.upperBound)
        XCTAssertFalse(mode.speakJobUpdates)
    }

    func testAnOldSpeakRepliesKeyIsIgnoredAndTheRestOfSpeechLoads() throws {
        for value in ["automatic", "always", "never", "sometimes"] {
            try write(#"{"speech":{"speakReplies":"\#(value)","voice":"bf_emma"}}"#)
            let (config, error) = Config.load(from: file)
            XCTAssertNil(error, "the removed key does not void the file")
            XCTAssertEqual(config.speech.voice, "bf_emma", "the rest of the section is kept")
        }
    }

    func testSavingNeverWritesSpeakReplies() throws {
        try write(#"{"speech":{"speakReplies":"never"}}"#)
        let config = Config.load(from: file).config
        try config.save(to: file)
        // `desktopControl.speakReplies` is a different, current key; only the removed `speech.speakReplies` must not come back.
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let speech = try XCTUnwrap(saved["speech"] as? [String: Any])
        XCTAssertNil(speech["speakReplies"])
    }

    func testOldSpeechAndVoiceModeSwitchesAreStillReadable() throws {
        for (speech, voiceMode) in [(false, false), (true, false), (false, true), (true, true)] {
            try write(#"{"speech":{"enabled":\#(speech),"voice":"bf_emma"},"voiceMode":{"enabled":\#(voiceMode),"listenWith":"wispr","model":"haiku"}}"#)
            let (config, error) = Config.load(from: file)
            XCTAssertNil(error, "the old keys are still readable")
            XCTAssertEqual(config.speech.voice, "bf_emma", "the rest of the section is kept")
        }
    }

    func testOldVoiceModeShortcutMovesToTheNewDefaultAndACustomOneStays() throws {
        try write(#"{"hotkeys":{"voiceMode":"cmd+opt+ctrl+v"}}"#)
        XCTAssertEqual(Config.load(from: file).config.hotkeys.voiceMode, "ctrl+shift+v")
        try write(#"{"hotkeys":{"voiceMode":"cmd+opt+k"}}"#)
        XCTAssertEqual(Config.load(from: file).config.hotkeys.voiceMode, "cmd+opt+k")
        try write(#"{"hotkeys":{"voiceMode":""}}"#)
        XCTAssertEqual(Config.load(from: file).config.hotkeys.voiceMode, "", "an empty shortcut stays off")
    }

    func testPartialTasksSectionKeepsOtherSections() throws {
        try write(#"{"tasks":{"meetingSuggestions":false}}"#)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertFalse(config.tasks.meetingSuggestions)
        XCTAssertEqual(config.meetings, Config.Meetings())
    }

    func testVoiceKeysRoundTrip() throws {
        var config = Config()
        config.voice = Config.Voice(enabled: true, baseUrl: "https://api.groq.com/openai/v1", model: "whisper-large-v3-turbo")
        try config.save(to: file)
        XCTAssertEqual(Config.load(from: file).config, config)
        let data = try Data(contentsOf: file)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let voice = try XCTUnwrap(root["voice"] as? [String: Any])
        XCTAssertFalse(voice.keys.contains { $0.lowercased().contains("apikey") })
    }

    func testOldConfigWithoutSpeechKeysUsesTheDefaults() throws {
        try write(#"{"voice":{"enabled":true}}"#)
        let config = Config.load(from: file).config
        XCTAssertEqual(config.speech, Config.Speech())
        XCTAssertEqual(config.speech.model, "mlx-community/Kokoro-82M-bf16")
        XCTAssertEqual(config.speech.voice, "am_puck")
        XCTAssertEqual(config.speech.speed, 1)
    }

    func testSpeechSpeedIsClamped() throws {
        try write(#"{"speech":{"speed":1.6}}"#)
        XCTAssertEqual(Config.load(from: file).config.speech.speed, 1.6)
        try write(#"{"speech":{"speed":9}}"#)
        XCTAssertEqual(Config.load(from: file).config.speech.speed, Config.Speech.speedRange.upperBound)
        try write(#"{"speech":{"speed":0}}"#)
        XCTAssertEqual(Config.load(from: file).config.speech.speed, Config.Speech.speedRange.lowerBound)
    }

    func testBlankSpeechModelAndVoiceMeanDefaults() throws {
        try write(#"{"speech":{"model":"  ","voice":" bf_emma "}}"#)
        var speech = Config.load(from: file).config.speech
        XCTAssertEqual(speech.model, Config.Speech.defaultModel)
        XCTAssertEqual(speech.voice, "bf_emma")
        try write(#"{"speech":{"voice":""}}"#)
        speech = Config.load(from: file).config.speech
        XCTAssertEqual(speech.voice, Config.Speech.defaultVoice)
    }

    func testSpeechKeysRoundTrip() throws {
        var config = Config()
        config.speech = Config.Speech(model: "gpt-4o-mini-tts", voice: "nova")
        try config.save(to: file)
        XCTAssertEqual(Config.load(from: file).config, config)
    }
}

final class ShortcutTests: XCTestCase {
    func testParsesAndDisplays() {
        XCTAssertEqual(Shortcut.display("cmd+opt+g"), "⌥⌘G")
        XCTAssertEqual(Shortcut.display("ctrl+shift+space"), "⌃⇧Space")
        XCTAssertEqual(Shortcut.display("Command + Option + G"), "⌥⌘G", "case and spaces don't matter")
        XCTAssertEqual(Shortcut.display("f5"), "F5")
        XCTAssertEqual(Shortcut.display("shift+f5"), "⇧F5")
    }

    func testRejectsShortcutsThatWouldHijackTyping() {
        XCTAssertNil(Shortcut("g"))
        XCTAssertNil(Shortcut("shift+a"), "Shift alone would swallow capital letters")
    }

    func testRejectsUnknownKeysAndModifiers() {
        XCTAssertNil(Shortcut(""))
        XCTAssertNil(Shortcut("cmd+foo"))
        XCTAssertNil(Shortcut("hyper+g"))
    }

    func testTextRoundTrips() {
        for text in ["cmd+opt+shift+g", "ctrl+opt+cmd+j", "cmd+f12", "opt+/"] {
            let shortcut = Shortcut(text)
            XCTAssertNotNil(shortcut, text)
            XCTAssertEqual(shortcut.flatMap { Shortcut($0.text) }, shortcut, text)
        }
    }
}

extension ConfigTests {
    func testWindowAutoHideIsOffByDefaultAndSavesWithoutTouchingOtherKeys() throws {
        try """
        { "pet": { "name": "Boo" } }
        """.write(to: file, atomically: true, encoding: .utf8)
        var (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertFalse(config.window.autoHide)
        XCTAssertEqual(config.pet.name, "Boo")
        try config.save(to: file)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let window = try XCTUnwrap(saved["window"] as? [String: Any])
        XCTAssertEqual(window["autoHide"] as? Bool, false)
        XCTAssertEqual(window["appearance"] as? String, "system")
        XCTAssertEqual((saved["pet"] as? [String: Any])?["name"] as? String, "Boo")
        config.window.autoHide = true
        try config.save(to: file)
        XCTAssertTrue(Config.load(from: file).config.window.autoHide)
    }

    func testKeepOnTopIsOnByDefaultAndSaves() throws {
        try """
        { "window": { "autoHide": true } }
        """.write(to: file, atomically: true, encoding: .utf8)
        var (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertTrue(config.window.keepOnTop)
        XCTAssertTrue(Config().window.keepOnTop)
        config.window.keepOnTop = false
        try config.save(to: file)
        let loaded = Config.load(from: file).config
        XCTAssertFalse(loaded.window.keepOnTop)
        XCTAssertTrue(loaded.window.autoHide)
    }

    func testAnUnknownAppearanceFallsBackToSystem() throws {
        try """
        { "window": { "appearance": "neon" } }
        """.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load(from: file).config.window.appearance, "system")
        try """
        { "window": { "appearance": "dark" } }
        """.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load(from: file).config.window.appearance, "dark")
    }

    func testPetSizeDefaultsToMediumWhenMissingOrUnknownAndKeepsTheThreeScales() throws {
        XCTAssertEqual(Config().window.petSize, "medium")
        XCTAssertEqual(Config.Window.PetSize.allCases.map(\.scale), [0.48, 0.6, 0.75])
        XCTAssertEqual(Config.Window.PetSize.allCases.map(\.label), ["Small", "Medium", "Large"])

        // A config.json from before the setting has no `petSize` and must still load, as Medium.
        try """
        { "window": { "textSize": "large" } }
        """.write(to: file, atomically: true, encoding: .utf8)
        let (older, olderError) = Config.load(from: file)
        XCTAssertNil(olderError)
        XCTAssertEqual(older.window.petSize, "medium")
        XCTAssertEqual(older.window.resolvedPetSize, .medium)

        try """
        { "window": { "petSize": "huge" } }
        """.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load(from: file).config.window.petSize, "medium")

        for size in Config.Window.PetSize.allCases {
            try """
            { "window": { "petSize": "\(size.rawValue)" } }
            """.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(Config.load(from: file).config.window.resolvedPetSize, size)
        }
    }

    func testWindowTextSizeDefaultsToMediumSanitizesUnknownAndStepsWithinBounds() throws {
        XCTAssertEqual(Config().window.textSize, "medium")
        XCTAssertEqual(Config().window.resolvedTextSize, .medium)
        XCTAssertEqual(Config.Window.TextSize.medium.scale, 1.0)

        try """
        { "window": { "textSize": "huge" } }
        """.write(to: file, atomically: true, encoding: .utf8)
        let (fallback, fallbackError) = Config.load(from: file)
        XCTAssertNil(fallbackError)
        XCTAssertEqual(fallback.window.textSize, "medium")
        XCTAssertEqual(fallback.window.resolvedTextSize, .medium)

        for size in Config.Window.TextSize.allCases {
            try """
            { "window": { "textSize": "\(size.rawValue)" } }
            """.write(to: file, atomically: true, encoding: .utf8)
            let (loaded, error) = Config.load(from: file)
            XCTAssertNil(error)
            XCTAssertEqual(loaded.window.textSize, size.rawValue)
            XCTAssertEqual(loaded.window.resolvedTextSize, size)
        }

        // Stepping clamps at the ends and scale strictly increases.
        XCTAssertEqual(Config.Window.TextSize.small.smaller, .small)
        XCTAssertFalse(Config.Window.TextSize.small.canDecrease)
        XCTAssertTrue(Config.Window.TextSize.small.canIncrease)
        XCTAssertEqual(Config.Window.TextSize.small.larger, .medium)
        XCTAssertEqual(Config.Window.TextSize.medium.larger, .large)
        XCTAssertEqual(Config.Window.TextSize.large.larger, .extraLarge)
        XCTAssertEqual(Config.Window.TextSize.extraLarge.larger, .extraLarge)
        XCTAssertFalse(Config.Window.TextSize.extraLarge.canIncrease)
        XCTAssertTrue(Config.Window.TextSize.extraLarge.canDecrease)
        XCTAssertEqual(Config.Window.TextSize.extraLarge.smaller, .large)
        let scales = Config.Window.TextSize.allCases.map(\.scale)
        XCTAssertEqual(scales, scales.sorted())
        XCTAssertEqual(Set(scales).count, Config.Window.TextSize.allCases.count)
    }

    func testMemoryAutoRecallDefaultsDecodeAndClamping() throws {
        let defaults = Config().memory
        XCTAssertTrue(defaults.autoRecall)
        XCTAssertEqual(defaults.autoRecallTokens, 400)

        try write(#"{"memory":{"autoRecall":false,"autoRecallTokens":650}}"#)
        let (loaded, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertFalse(loaded.memory.autoRecall)
        XCTAssertEqual(loaded.memory.autoRecallTokens, 650)

        // Missing autoRecall keys keep their defaults when other memory keys are set.
        try write(#"{"memory":{"recallBytesMe":5000}}"#)
        let (partial, partialError) = Config.load(from: file)
        XCTAssertNil(partialError)
        XCTAssertTrue(partial.memory.autoRecall)
        XCTAssertEqual(partial.memory.autoRecallTokens, 400)

        // Clamping: negative clamps to 0, oversized clamps to upperBound (2000), 0 stays 0.
        try write(#"{"memory":{"autoRecallTokens":-50}}"#)
        XCTAssertEqual(Config.load(from: file).config.memory.autoRecallTokens, 0)

        try write(#"{"memory":{"autoRecallTokens":0}}"#)
        XCTAssertEqual(Config.load(from: file).config.memory.autoRecallTokens, 0)

        try write(#"{"memory":{"autoRecallTokens":99999}}"#)
        XCTAssertEqual(Config.load(from: file).config.memory.autoRecallTokens, Config.Memory.autoRecallTokensRange.upperBound)
    }

    func testStorageCleanupSettingsDefaultsDecodeAndSanitizing() throws {
        let defaults = Config()
        XCTAssertNil(defaults.pet.origin)
        XCTAssertEqual(defaults.pet.agentOrigins, [:])
        XCTAssertFalse(defaults.window.sidebarCollapsed)
        XCTAssertFalse(defaults.onboardingDone)

        try write(#"{"pet":{"origin":{"x":120.5,"y":340},"agentOrigins":{"agent-2":{"x":50,"y":60}}},"window":{"sidebarCollapsed":true},"onboardingDone":true}"#)
        let (loaded, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertEqual(loaded.pet.origin, Config.Point(x: 120.5, y: 340))
        XCTAssertEqual(loaded.pet.agentOrigins, ["agent-2": Config.Point(x: 50, y: 60)])
        XCTAssertTrue(loaded.window.sidebarCollapsed)
        XCTAssertTrue(loaded.onboardingDone)

        var bad = Config()
        bad.pet.origin = Config.Point(x: .nan, y: 10)
        bad.pet.agentOrigins = ["": Config.Point(x: 1, y: 2), "ok": Config.Point(x: 3, y: 4), "inf": Config.Point(x: .infinity, y: 0)]
        let clean = bad.sanitized()
        XCTAssertNil(clean.pet.origin)
        XCTAssertEqual(clean.pet.agentOrigins, ["ok": Config.Point(x: 3, y: 4)])
    }

    func testWindowShowPetDefaultAndDecode() throws {
        XCTAssertTrue(Config().window.showPet)

        try write(#"{"window":{"showPet":false}}"#)
        let (loaded, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertFalse(loaded.window.showPet)
        XCTAssertTrue(loaded.window.keepOnTop)

        try write(#"{"window":{"autoHide":true}}"#)
        let (partial, partialError) = Config.load(from: file)
        XCTAssertNil(partialError)
        XCTAssertTrue(partial.window.showPet)
        XCTAssertTrue(partial.window.autoHide)
    }
}
