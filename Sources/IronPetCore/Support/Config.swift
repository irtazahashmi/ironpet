import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

/// User settings in `~/.ironpet/config.json`. The file only needs the keys the user changed: whatever it has is
/// laid over the defaults below. Defaults are conservative: nothing that reaches the network or copies
/// credentials is on until the user turns it on.
package struct Config: Codable, Equatable {
    package init(
        pet: Pet = Pet(),
        chat: Chat = Chat(),
        window: Window = Window(),
        openIn: String = "auto",
        editors: [Editor] = [],
        hotkeys: Hotkeys = Hotkeys(),
        shortcuts: [String: String] = [:],
        reminders: Reminders = Reminders(),
        nudges: Nudges = Nudges(),
        integrations: Integrations = Integrations(),
        automations: Automations = Automations(),
        skills: Skills = Skills(),
        terminal: Terminal = Terminal(),
        tasks: Tasks = Tasks(),
        jobs: Jobs = Jobs(),
        welcomeBack: WelcomeBack = WelcomeBack(),
        voice: Voice = Voice(),
        speech: Speech = Speech(),
        voiceMode: VoiceMode = VoiceMode(),
        meetings: Meetings = Meetings(),
        telegram: Telegram = Telegram(),
        screenCapture: ScreenCapture = ScreenCapture(),
        review: Review = Review(),
        desktopControl: DesktopControl = DesktopControl(),
        memory: Memory = Memory(),
        replyDraft: ReplyDraft = ReplyDraft(),
        journal: Journal = Journal(),
        remote: Remote = Remote(),
        updates: Updates = Updates(),
        apiKeys: APIKeyList = APIKeyList(),
        onboardingDone: Bool = false
    ) {
        self.pet = pet
        self.chat = chat
        self.window = window
        self.openIn = openIn
        self.editors = editors
        self.hotkeys = hotkeys
        self.shortcuts = shortcuts
        self.reminders = reminders
        self.nudges = nudges
        self.integrations = integrations
        self.automations = automations
        self.skills = skills
        self.terminal = terminal
        self.tasks = tasks
        self.jobs = jobs
        self.welcomeBack = welcomeBack
        self.voice = voice
        self.speech = speech
        self.voiceMode = voiceMode
        self.meetings = meetings
        self.telegram = telegram
        self.screenCapture = screenCapture
        self.review = review
        self.desktopControl = desktopControl
        self.memory = memory
        self.replyDraft = replyDraft
        self.journal = journal
        self.remote = remote
        self.updates = updates
        self.apiKeys = apiKeys
        self.onboardingDone = onboardingDone
    }

    /// A screen point saved in `config.json`, such as a pet window's origin.
    package struct Point: Codable, Equatable, Sendable {
        package init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }

        package var x: Double
        package var y: Double
        package var isFinite: Bool { x.isFinite && y.isFinite }
    }

    package struct Pet: Codable, Equatable {
        package init(name: String = "Ghost", sprite: String? = nil, origin: Point? = nil, agentOrigins: [String: Point] = [:]) {
            self.name = name
            self.sprite = sprite
            self.origin = origin
            self.agentOrigins = agentOrigins
        }

        package var name = "Ghost"
        /// Path to a sprite sheet in the Codex pet v2 layout. Unset: `~/.ironpet/pet/spritesheet.png`, else the
        /// bundled Ghost.
        package var sprite: String?
        /// Saved screen origin of the default pet window. Nil uses the default bottom-right spot.
        package var origin: Point?
        /// Saved screen origins of additional agent pets, keyed by agent id.
        package var agentOrigins: [String: Point] = [:]
    }

    /// Global shortcuts like `"cmd+opt+g"`. An empty string turns a shortcut off.
    package struct Hotkeys: Codable, Equatable {
        package init(
            chat: String = "cmd+opt+g",
            captureWindow: String = "cmd+opt+shift+g",
            captureRegion: String = "cmd+opt+ctrl+g",
            voice: String = "cmd+opt+v",
            meeting: String = "",
            voiceMode: String = Hotkeys.defaultVoiceMode,
            copyVersion: String = "",
            dictation: String = "ctrl+opt+space",
            replyDraft: String = "ctrl+opt+r",
            desktopAgent: String = "ctrl+opt+d"
        ) {
            self.chat = chat
            self.captureWindow = captureWindow
            self.captureRegion = captureRegion
            self.voice = voice
            self.meeting = meeting
            self.voiceMode = voiceMode
            self.copyVersion = copyVersion
            self.dictation = dictation
            self.replyDraft = replyDraft
            self.desktopAgent = desktopAgent
        }

        package var chat = "cmd+opt+g"
        package var captureWindow = "cmd+opt+shift+g"
        package var captureRegion = "cmd+opt+ctrl+g"
        /// Starts and stops a voice note (see `Voice.holdToTalk`). Only registered while voice notes are on.
        package var voice = "cmd+opt+v"
        /// Starts the meeting picker, or stops a running meeting. No default binding. Only registered while meeting
        /// transcripts are on.
        package var meeting = ""
        /// Records one spoken message and sends it to the primary chat. Only registered while voice notes are on, because it
        /// transcribes with the same server. Control+Shift+V is "Paste and Match Style" in many Mac apps; the shortcut
        /// is configurable, and an empty string turns it off.
        package var voiceMode = Hotkeys.defaultVoiceMode
        package static let defaultVoiceMode = "ctrl+shift+v"
        /// The default before spoken messages went into the primary chat. Config files that still hold it move to the new one.
        package static let previousVoiceMode = "cmd+opt+ctrl+v"
        /// Copies the app version and commit to the clipboard. No default binding.
        package var copyVersion = ""
        /// Starts and stops dictation into whatever text field has focus in any app. Empty turns it off. Only
        /// registered while voice notes are on, because it transcribes with the same server.
        package var dictation = "ctrl+opt+space"
        /// Reads the conversation in the frontmost window on demand and shows a drafted reply beside the message field. Empty turns it
        /// off. It needs Accessibility, not the screen capture switch.
        package var replyDraft = "ctrl+opt+r"
        /// Records a request and hands it to the desktop agent, which carries it out on screen. Empty turns it off. Only registered
        /// while desktop control and voice notes are on, because it needs Accessibility and transcribes with the same server.
        package var desktopAgent = "ctrl+opt+d"
    }

    /// Voice notes: record the mic and send the audio to an OpenAI-compatible transcription server. The API key is
    /// not here; it lives in the Keychain (`VoiceKey`).
    package struct Voice: Codable, Equatable {
        package init(
            enabled: Bool = false,
            baseUrl: String = "http://localhost:8000/v1",
            model: String = "mlx-community/parakeet-tdt-0.6b-v3",
            holdToTalk: Bool = true,
            provider: VoiceProvider = .server,
            transcriptionModel: SpeechModelID = .parakeetUltra,
            removeFillerWords: Bool = true
        ) {
            self.removeFillerWords = removeFillerWords
            self.provider = provider
            self.transcriptionModel = transcriptionModel
            self.enabled = enabled
            self.baseUrl = baseUrl
            self.model = model
            self.holdToTalk = holdToTalk
        }

        /// Off by default: turning it on is what lets audio leave the Mac.
        package var enabled = false
        /// The server's base URL; `/audio/transcriptions` is added to it.
        package var baseUrl = "http://localhost:8000/v1"
        package var model = "mlx-community/parakeet-tdt-0.6b-v3"
        /// On: hold the shortcut to record and release to transcribe. Off: press once to start and again to stop.
        package var holdToTalk = true
        /// `server` uses the base URL, model and key above. `onDevice` runs downloaded models on this Mac and ignores them.
        /// Stays `server` for every existing config file, so a configured server keeps working unchanged.
        package var provider = VoiceProvider.server
        /// The on-device engine that turns speech into text: Parakeet, or Whisper Large v3 Turbo once it is downloaded. Parakeet is the default.
        package var transcriptionModel = SpeechModelID.parakeetUltra

        // Config files from before the engine choice lack these keys, and each missing key keeps its default. A `dictationLanguage` key from an older file is ignored: the speech engines always detect the language.
        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
            baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl) ?? baseUrl
            model = try c.decodeIfPresent(String.self, forKey: .model) ?? model
            holdToTalk = try c.decodeIfPresent(Bool.self, forKey: .holdToTalk) ?? holdToTalk
            provider = try c.decodeIfPresent(VoiceProvider.self, forKey: .provider) ?? provider
            transcriptionModel = try c.decodeIfPresent(SpeechModelID.self, forKey: .transcriptionModel) ?? transcriptionModel
            removeFillerWords = try c.decodeIfPresent(Bool.self, forKey: .removeFillerWords) ?? removeFillerWords
        }
        /// Takes "um", "uh" and stutters out of every final transcript (`TranscriptCleanup`). The language of each transcript comes from
        /// the speech engine or the text (`TranscriptLanguage`), not from a setting.
        package var removeFillerWords = true
    }

    /// Spoken replies: Ghost reads chat replies aloud with a voice from an OpenAI-compatible speech server. Uses the
    /// server in `voice` (base URL, Keychain key). Replies are read on their own only in voice mode; a reply's speaker
    /// button reads it at any time. Config files from before voice mode owned this hold `speakReplies`; the key is ignored.
    package struct Speech: Codable, Equatable {
        package init(
            model: String = Speech.defaultModel,
            voice: String = Speech.defaultVoice,
            speed: Double = Speech.defaultSpeed,
            onDeviceModel: SpeechModelID = .kokoro
        ) {
            self.model = model
            self.voice = voice
            self.speed = speed
            self.onDeviceModel = onDeviceModel
        }

        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            model = try c.decodeIfPresent(String.self, forKey: .model) ?? Speech.defaultModel
            voice = try c.decodeIfPresent(String.self, forKey: .voice) ?? Speech.defaultVoice
            speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? Speech.defaultSpeed
            onDeviceModel = try c.decodeIfPresent(SpeechModelID.self, forKey: .onDeviceModel) ?? .kokoro
        }

        package var model = Speech.defaultModel
        /// One of the model's voices, such as Kokoro's `am_puck` or OpenAI's `nova`.
        package var voice = Speech.defaultVoice
        /// Playback speed sent with each request; 1 is the model's normal pace.
        package var speed = Speech.defaultSpeed
        /// The text-to-speech model that runs on this Mac when voice runs "on this Mac": Kokoro, or Supertonic-3 once it is downloaded.
        /// Only the user changes it. Kokoro is the default, and a config file from before this key keeps it.
        package var onDeviceModel = SpeechModelID.kokoro

        /// The user picked a text-to-speech model. The voice stays when the model has it, and otherwise becomes the model's default voice,
        /// so the voice list never shows a voice from the other model. Nothing but the user's pick calls this.
        package mutating func choose(onDeviceModel model: SpeechModelID) {
            onDeviceModel = model
            if !Synthesizer.onDeviceVoices(for: model).contains(voice) {
                voice = model == .kokoro ? Speech.defaultVoice : Synthesizer.defaultOnDeviceVoice(for: model)
            }
        }

        /// Whether a speech model is set. That is all reading a reply aloud needs, from the speaker button or in voice mode.
        package var canSpeak: Bool { !model.trimmingCharacters(in: .whitespaces).isEmpty }

        package static let defaultModel = "mlx-community/Kokoro-82M-bf16"
        package static let defaultVoice = "am_puck"
        package static let defaultSpeed = 1.0
        package static let speedRange = 0.5...2.0
    }

    /// Spoken messages: a shortcut records one utterance through ironpet's microphone and sends it to the primary chat.
    /// The key keeps its old name, `voiceMode`, so existing config files still load.
    package struct VoiceMode: Codable, Equatable {
        package init(silenceSeconds: Int = Int(VoiceTurnDetector.defaultSilence), endPauseSeconds: Double = VoiceMode.defaultEndPauseSeconds, speakJobUpdates: Bool = true,
                         wakeWord: Bool = false) {
            self.silenceSeconds = silenceSeconds
            self.endPauseSeconds = endPauseSeconds
            self.speakJobUpdates = speakJobUpdates
            self.wakeWord = wakeWord
        }

        /// Listening stops after this long with nothing said.
        package var silenceSeconds = Int(VoiceTurnDetector.defaultSilence)
        /// A spoken message is sent after this long without speech, once something was said.
        package var endPauseSeconds = VoiceMode.defaultEndPauseSeconds
        /// Speak up when a job started during a spoken turn finishes, fails or needs an OK.
        package var speakJobUpdates = true
        /// Saying "Hey <pet name>" starts a spoken conversation. Off by default because it keeps the microphone open. The Mac
        /// listens for the phrase on its own, with the on-device speech model, and `silenceSeconds` with nothing said ends the
        /// conversation it started.
        package var wakeWord = false

        package static let silenceRange = 5...120
        package static let defaultEndPauseSeconds = VoiceTurnDetector.defaultEndPause
        package static let endPauseRange = 1.0...10.0
    }

    /// Meeting transcripts: the mic and one app's audio go to the voice server in chunks, and an agent summarizes the
    /// result. Uses the server in `voice` (base URL, model, Keychain key).
    package struct Meetings: Codable, Equatable {
        package init(
            enabled: Bool = false,
            lastApp: String = "",
            summaryAgent: String = "claude",
            summaryModel: String? = nil,
            autoSummary: Bool = true,
            offerToRecordCalls: Bool = true,
            suggestRoomRecordings: Bool = false,
            ignoredMicApps: [String] = [],
            recogniseSpeakers: Bool = false,
            transcriptCharacters: Int = Meetings.defaultTranscriptCharacters
        ) {
            self.enabled = enabled
            self.lastApp = lastApp
            self.summaryAgent = summaryAgent
            self.summaryModel = summaryModel
            self.autoSummary = autoSummary
            self.offerToRecordCalls = offerToRecordCalls
            self.suggestRoomRecordings = suggestRoomRecordings
            self.ignoredMicApps = ignoredMicApps
            self.recogniseSpeakers = recogniseSpeakers
            self.transcriptCharacters = transcriptCharacters
        }

        /// Off by default: turning it on lets meeting audio leave the Mac and the transcript reach an agent.
        package var enabled = false
        /// Bundle id of the app recorded last time, or `"all"` for all system audio. Empty until the first meeting.
        package var lastApp = ""
        /// An ACP agent id from `AgentCatalog`, such as `"claude"` or `"cursor"`.
        package var summaryAgent = "claude"
        /// nil uses the agent's default model.
        package var summaryModel: String?
        /// Run the summary agent as soon as the transcript is final.
        package var autoSummary = true
        /// Ghost offers to record when another app holds the microphone for a call. Only applies with `enabled` on.
        package var offerToRecordCalls = true
        /// Ghost reads your calendar and, shortly before an event that has a location and no call link, offers to record it
        /// in the room. Off by default, and turning it on is what asks macOS for calendar access. Only applies with `enabled` on.
        package var suggestRoomRecordings = false
        /// Bundle id prefixes of apps that never count as a call, on top of the built-in list in `CallApps`. Dictation
        /// and voice assistants go here. Applies to call offers and to holding back spoken replies.
        package var ignoredMicApps: [String] = []
        /// Splits "Them" into individual speakers and recognises voices the user has named. Off by default because
        /// voiceprints are biometric data. Turning it on downloads the models once.
        package var recogniseSpeakers = false
        /// The summary reads the last this many characters of a transcript. The start of a longer one is cut, and the summary says so.
        package var transcriptCharacters = Meetings.defaultTranscriptCharacters

        package static let defaultTranscriptCharacters = 300_000
        package static let transcriptCharactersRange = 20_000...2_000_000
    }

    /// Screen capture: ironpet reads the text of the window you are using through Accessibility and keeps it, redacted, in its local
    /// database. Agents you run read it through MCP tools. Off by default. With it off nothing is read and no permission prompt appears.
    package struct ScreenCapture: Codable, Equatable {
        package init(enabled: Bool = false, ocr: Bool = false, retentionDays: Int = 30, excludedApps: [String] = []) {
            self.enabled = enabled
            self.ocr = ocr
            self.retentionDays = retentionDays
            self.excludedApps = excludedApps
        }

        package var enabled = false
        /// When a window exposes no text, take a screenshot of it and read the text on this Mac. The image is never saved. Turning this
        /// on asks for Screen Recording permission.
        package var ocr = false
        /// Captures older than this are deleted.
        package var retentionDays = 30
        /// Bundle ids or names of apps never captured at all. Password managers are always excluded and do not need to be listed.
        package var excludedApps: [String] = []
    }

    /// The daily journal: once an hour while the user is active, and once more when the day ends, the active agent writes a few
    /// short sections about what the user did, from the screen captures, meetings, tasks, chat and agent runs ironpet already
    /// keeps. Entries stay in `ironpet.db`. With screen capture off the entry is built without screen text.
    package struct Journal: Codable, Equatable {
        package init(enabled: Bool = true, retentionDays: Int = Journal.defaultRetentionDays) {
            self.enabled = enabled
            self.retentionDays = retentionDays
        }

        package static let defaultRetentionDays = 365
        package static let retentionDaysRange = 7...3650

        package var enabled = true
        /// Entries older than this are deleted. It is separate from `screenCapture.retentionDays`, because an entry is a few lines.
        package var retentionDays = Journal.defaultRetentionDays
    }

    /// The weekly review of where the time went, and the rules that name projects in the time ledger. The review reads the ledger, so it
    /// runs only while screen capture is on.
    package struct Review: Codable, Equatable {
        package init(enabled: Bool = true, weekday: Int = 6, hour: Int = 16, minute: Int = 0, projectRules: [ProjectRule] = []) {
            self.enabled = enabled
            self.weekday = weekday
            self.hour = hour
            self.minute = minute
            self.projectRules = projectRules
        }

        /// A rule that files time under a project: a page address pattern such as `github.com/acme/*` (`*` matches any text), or an app
        /// name or bundle id.
        package struct ProjectRule: Codable, Equatable, Identifiable {
            package init(pattern: String, project: String) {
                self.pattern = pattern
                self.project = project
            }

            package var pattern: String
            package var project: String
            package var id: String { pattern + "\u{1F}" + project }
        }

        /// Off skips the weekly review. The ledger keeps counting while capture is on.
        package var enabled = true
        /// 1 is Sunday and 7 is Saturday, as `Calendar` counts. The default is Friday.
        package var weekday = 6
        package var hour = 16
        package var minute = 0
        package var projectRules: [ProjectRule] = []

        package static let maxRules = 50

        package func normalized() -> Review {
            var r = self
            r.weekday = min(7, max(1, weekday))
            r.hour = min(23, max(0, hour))
            r.minute = min(59, max(0, minute))
            var seen = Set<String>()
            r.projectRules = projectRules.compactMap { rule in
                let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                let project = rule.project.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !pattern.isEmpty, !project.isEmpty, seen.insert(pattern.lowercased()).inserted else { return nil }
                return ProjectRule(pattern: pattern, project: project)
            }.prefix(Self.maxRules).map { $0 }
            return r
        }
    }

    /// The shape of the desktop helper's companion beside the pet. The Mac UI draws it.
    package enum DesktopCompanion: String, Codable, CaseIterable, Equatable, Identifiable {
        case flame, star, heart

        package var id: String { rawValue }
        package var displayName: String { rawValue.capitalized }
    }

    /// Desktop control: agents you run in ironpet read and operate other apps through Accessibility (the `desktop_*` MCP tools). Off by
    /// default. Actions on elements that say send, pay, delete, submit or buy always wait for your approval.
    package struct DesktopControl: Codable, Equatable {
        package init(enabled: Bool = false, agentEndPauseSeconds: Double = DesktopControl.defaultAgentEndPauseSeconds,
                     agentProvider: DesktopAgentProvider = .anthropic, agentModel: String = "",
                     companion: DesktopCompanion = .flame, elementList: Bool = true, taskLimit: DesktopTaskLimit = DesktopTaskLimit(),
                     showStatusLabel: Bool = true, speakReplies: Bool = false, showTaskTime: Bool = false,
                     flameHome: DesktopFlameHome? = nil, saveFramesFolder: String = "",
                     stopWords: [String] = DesktopInterruptWords.defaults.stop, waitWords: [String] = DesktopInterruptWords.defaults.wait,
                     agentEffort: DesktopEffortLevel = .low, agentEffortMax: DesktopEffortLevel = .high,
                     wakeWord: Bool = false) {
            self.wakeWord = wakeWord
            self.agentEffort = agentEffort
            self.agentEffortMax = agentEffortMax
            self.stopWords = stopWords
            self.waitWords = waitWords
            self.saveFramesFolder = saveFramesFolder
            self.flameHome = flameHome
            self.showTaskTime = showTaskTime
            self.speakReplies = speakReplies
            self.showStatusLabel = showStatusLabel
            self.taskLimit = taskLimit
            self.companion = companion
            self.elementList = elementList
            self.enabled = enabled
            self.agentEndPauseSeconds = agentEndPauseSeconds
            self.agentProvider = agentProvider
            self.agentModel = agentModel
        }

        // Config files from before the provider choice lack these keys, and each missing key keeps its default.
        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
            agentEndPauseSeconds = try c.decodeIfPresent(Double.self, forKey: .agentEndPauseSeconds) ?? agentEndPauseSeconds
            agentProvider = (try? c.decodeIfPresent(DesktopAgentProvider.self, forKey: .agentProvider)) ?? agentProvider
            agentModel = try c.decodeIfPresent(String.self, forKey: .agentModel) ?? agentModel
            speech = try? c.decodeIfPresent(DesktopSpeechChoice.self, forKey: .speech)
            companion = (try? c.decodeIfPresent(DesktopCompanion.self, forKey: .companion)) ?? companion
            elementList = try c.decodeIfPresent(Bool.self, forKey: .elementList) ?? elementList
            taskLimit = (try? c.decodeIfPresent(DesktopTaskLimit.self, forKey: .taskLimit)) ?? taskLimit
            showStatusLabel = try c.decodeIfPresent(Bool.self, forKey: .showStatusLabel) ?? showStatusLabel
            speakReplies = try c.decodeIfPresent(Bool.self, forKey: .speakReplies) ?? speakReplies
            showTaskTime = try c.decodeIfPresent(Bool.self, forKey: .showTaskTime) ?? showTaskTime
            flameHome = try? c.decodeIfPresent(DesktopFlameHome.self, forKey: .flameHome)
            saveFramesFolder = try c.decodeIfPresent(String.self, forKey: .saveFramesFolder) ?? saveFramesFolder
            stopWords = try c.decodeIfPresent([String].self, forKey: .stopWords) ?? stopWords
            waitWords = try c.decodeIfPresent([String].self, forKey: .waitWords) ?? waitWords
            agentEffort = (try? c.decodeIfPresent(DesktopEffortLevel.self, forKey: .agentEffort)) ?? agentEffort
            agentEffortMax = (try? c.decodeIfPresent(DesktopEffortLevel.self, forKey: .agentEffortMax)) ?? agentEffortMax
            wakeWord = try c.decodeIfPresent(Bool.self, forKey: .wakeWord) ?? wakeWord
        }

        /// Off by default. On, the microphone stays open and "Hey <companion>" ("Hey Flame") turns desktop mode on, the same as the
        /// shortcut. What is said right after the phrase becomes the helper's first request. It needs desktop control and voice notes.
        package var wakeWord = false

        /// The shape of the helper beside the pet. A missing or unknown value is `flame`.
        package var companion = DesktopCompanion.flame

        /// Off by default: the helper's end notices, the dollar notice and its questions, and the main agent's reply to a request the helper
        /// handed over, show as text and are not read aloud. On, they are spoken too. A voice-mode reply is not affected.
        package var speakReplies = false
        /// Where the desktop agent's speech-to-text runs. Nil keeps the earlier behaviour (Parakeet on this Mac for live listening).
        package var speech: DesktopSpeechChoice?

        package var enabled = false
        /// Which model the desktop agent runs on: an Anthropic key, an OpenAI key, or the ChatGPT plan through the Codex CLI.
        package var agentProvider = DesktopAgentProvider.anthropic
        /// The model for `agentProvider`. Empty means that provider's default (`DesktopAgentProvider.defaultModel`).
        package var agentModel = ""
        /// Each step sends the model a list of the front window's elements (id, role, label, centre in picture pixels) with the picture.
        /// Off, the picture goes alone and the elements stay available through `read_window` and `element_at`.
        package var elementList = true
        /// A task stops when its estimated cost reaches this amount. On at $10.00 by default; an old config without the key keeps that.
        package var taskLimit = DesktopTaskLimit()
        /// A few words under the flame say what the helper is doing, the action texts included. Off hides them all; cards and notices show either way.
        package var showStatusLabel = true
        /// Off by default: the task chip by the flame shows the task text only. On, it also shows how long the task has run ("under 1 min",
        /// "12 min"). Nothing else changes: chat times, the Helper log and the model's clock line are not affected.
        package var showTaskTime = false
        /// Where he dragged the flame to rest (part AR): a display and fractions of its visible frame. Nil rests beside the pet. The helper's
        /// Settings row "Reset flame position" clears it.
        package var flameHome: DesktopFlameHome?
        /// For troubleshooting: the folder where the helper saves each picture it sends to its model, with a JSON of the picture's facts. Empty
        /// is off. The environment variable `IRONPET_SAVE_FRAMES` wins when it is set. The pictures show the screen, with private windows and
        /// password fields already hidden.
        package var saveFramesFolder = ""
        /// The words that stop a running request, and the words that pause it, when he says them first in a sentence. An empty list turns
        /// that interrupt off. A missing key keeps the defaults; the lists are cleaned by `sanitized()` (`DesktopInterruptWords.parse`).
        package var stopWords = DesktopInterruptWords.defaults.stop
        package var waitWords = DesktopInterruptWords.defaults.wait
        /// How hard the helper's model thinks (part BA): the level a request starts at, and the highest level the model may set for itself
        /// with `set_effort`. A start above the maximum is clamped to it, and lowering the maximum below the start lowers the start with it.
        package var agentEffort = DesktopEffortLevel.low
        package var agentEffortMax = DesktopEffortLevel.high
        /// The model the next request uses: `agentModel`, or the provider's default when it is blank.
        package var effectiveAgentModel: String {
            let model = agentModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return model.isEmpty ? agentProvider.defaultModel : model
        }
        /// A sentence of the desktop agent is over after this long without new words, for every request, the first one included. The
        /// default is the pause under 1.2 s with the lowest split rate of hesitant requests in the measurement in `tools/helper-bench/end_pause.py`.
        package var agentEndPauseSeconds = DesktopControl.defaultAgentEndPauseSeconds

        package static let defaultAgentEndPauseSeconds = 1.1
        package static let agentEndPauseRange = 0.3...5.0
    }

    package struct Reminders: Codable, Equatable {
        package init(paused: Bool = false, idleResetMinutes: Double = 5, snoozeMinutes: Double = 10) {
            self.paused = paused
            self.idleResetMinutes = idleResetMinutes
            self.snoozeMinutes = snoozeMinutes
        }

        package struct Item: Codable, Equatable {
            package init(enabled: Bool = true, minutes: Double) {
                self.enabled = enabled
                self.minutes = minutes
            }

            package var enabled = true
            package var minutes: Double
        }

        /// No longer read by the automation engine; kept so an old `config.json` and the phone settings patch still decode.
        package var paused = false
        package var water = Item(minutes: 45)
        package var stretch = Item(minutes: 60)
        package var eyes = Item(minutes: 20)
        /// Being away from the keyboard this long resets every reminder.
        package var idleResetMinutes: Double = 5
        package var snoozeMinutes: Double = 10
    }

    /// How the pet speaks up on its own. Quiet mode holds back the optional bubbles (the welcome-back digest and new task
    /// suggestions). Work hours, when on, hold back those and the reminders outside the window. Approvals, failures and automations
    /// the user scheduled are never held back. The defaults keep the behaviour of earlier builds.
    package struct Nudges: Codable, Equatable {
        package init(mode: Mode = .proactive, workHours: WorkHours = WorkHours()) {
            self.mode = mode
            self.workHours = workHours
        }

        package enum Mode: String, Codable, CaseIterable, Equatable {
            case quiet, proactive
        }

        /// The days and hours the user works. Outside them the pet does not nudge. Off by default: nudges go out at any time.
        package struct WorkHours: Codable, Equatable {
            package init(enabled: Bool = false, start: String = "09:00", end: String = "18:00",
                         weekdays: [String] = ["mon", "tue", "wed", "thu", "fri"]) {
                self.enabled = enabled
                self.start = start
                self.end = end
                self.weekdays = weekdays
            }

            package var enabled = false
            /// 24-hour `HH:mm` on the Mac's clock.
            package var start = "09:00"
            package var end = "18:00"
            /// `mon` to `sun`.
            package var weekdays = ["mon", "tue", "wed", "thu", "fri"]

            package static let dayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

            /// Minutes after midnight for an `HH:mm` string, nil when it is not one.
            package static func minutes(_ text: String) -> Int? {
                let parts = text.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), (0..<24).contains(h), (0..<60).contains(m) else { return nil }
                return h * 60 + m
            }

            package static func text(minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60 % 24, minutes % 60) }

            /// An unreadable time falls back to the default, weekdays are lower-cased, de-duplicated and limited to real days, and an
            /// end that equals the start (an empty window) falls back to the default end.
            package func sanitized() -> WorkHours {
                var c = self
                if Self.minutes(c.start) == nil { c.start = WorkHours().start }
                if Self.minutes(c.end) == nil { c.end = WorkHours().end }
                if c.start == c.end { c.end = WorkHours().end == c.start ? "17:00" : WorkHours().end }
                var seen = Set<String>()
                c.weekdays = c.weekdays.map { $0.lowercased() }.filter { Self.dayNames.contains($0) && seen.insert($0).inserted }
                return c
            }

            /// Whether `date` is inside the window. A window whose end is before its start runs past midnight, and its weekday is the
            /// day it starts on.
            package func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
                guard let start = Self.minutes(start), let end = Self.minutes(end) else { return true }
                let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
                let now = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
                let today = Self.dayNames[((parts.weekday ?? 1) - 1) % 7]
                let yesterday = Self.dayNames[((parts.weekday ?? 1) + 5) % 7]
                if start < end { return weekdays.contains(today) && now >= start && now < end }
                return (weekdays.contains(today) && now >= start) || (weekdays.contains(yesterday) && now < end)
            }
        }

        /// Quiet by default would change behaviour for existing users, so the default is the earlier behaviour.
        package var mode = Mode.proactive
        package var workHours = WorkHours()

        /// Reminders hold back only outside the work hours: the user switched them on themselves.
        package func allowsReminder(at date: Date, calendar: Calendar = .current) -> Bool {
            !workHours.enabled || workHours.contains(date, calendar: calendar)
        }

        /// Optional bubbles need proactive mode as well as the work hours.
        package func allowsAnnouncement(at date: Date, calendar: Calendar = .current) -> Bool {
            mode == .proactive && allowsReminder(at: date, calendar: calendar)
        }
    }

    package struct Automations: Codable, Equatable {
        package init(logRetentionDays: Int = 14, autoFix: Bool = true, autoApprove: Bool = false, autoApproveBubbles: Bool = true,
                     ownRunLimit: Int = 50, keptThreads: Int = 50, runTimeoutSeconds: Int = 900) {
            self.logRetentionDays = logRetentionDays
            self.autoFix = autoFix
            self.autoApprove = autoApprove
            self.autoApproveBubbles = autoApproveBubbles
            self.ownRunLimit = ownRunLimit
            self.keptThreads = keptThreads
            self.runTimeoutSeconds = runTimeoutSeconds
        }

        /// Execution logs older than this many days are deleted.
        package var logRetentionDays = 14
        /// When an automation fails, send the error to the chat and ask the agent to fix it.
        package var autoFix = true
        /// Approve commands, scripts and prompts that an agent writes without asking. Off by default.
        package var autoApprove = false
        /// Show the "Auto-approved" bubble. Off skips only the bubble. The notification is still recorded.
        package var autoApproveBubbles = true
        /// An automation's own agent thread without a known transcript file starts a fresh thread after this many runs.
        package var ownRunLimit = 50
        /// Threads kept per automation. Older ones are deleted after a run.
        package var keptThreads = 50
        /// Seconds an automation's agent run may take before it is stopped.
        package var runTimeoutSeconds = 900

        package static let ownRunLimitRange = 1...500
        package static let keptThreadsRange = 1...500
        package static let runTimeoutSecondsRange = 60...7_200
    }

    package struct Skills: Codable, Equatable {
        package init(autoUpdate: Bool = true) {
            self.autoUpdate = autoUpdate
        }

        /// Install the skills that are missing for the agents found on this Mac, and update installed ones when ironpet ships a newer text.
        package var autoUpdate = true
    }

    /// The terminal node of a dashboard that runs on this computer.
    package struct Terminal: Codable, Equatable {
        package init(windowsShell: String = Terminal.defaultWindowsShell) {
            self.windowsShell = windowsShell
        }

        package static let defaultWindowsShell = "powershell"
        /// Windows only: the shell that runs a terminal node's command. `"powershell"` is `pwsh.exe` when it is on the PATH, else Windows
        /// PowerShell. `"cmd"` is `cmd.exe`. Any other value is read as `"powershell"`. There is no settings screen for it.
        package var windowsShell = Terminal.defaultWindowsShell
    }

    package struct Tasks: Codable, Equatable {
        package init(meetingSuggestions: Bool = true, meetingSuggestionBubbles: Bool = true, inboxScan: Bool = false,
                     inboxScanMinutes: Int = Tasks.defaultInboxScanMinutes, inboxScanScreen: Bool = false, inboxScanBubbles: Bool = true,
                     inboxReview: Bool = false, inboxReviewMinutes: Int = Tasks.defaultInboxReviewMinutes) {
            self.meetingSuggestions = meetingSuggestions
            self.meetingSuggestionBubbles = meetingSuggestionBubbles
            self.inboxScan = inboxScan
            self.inboxScanMinutes = inboxScanMinutes
            self.inboxScanScreen = inboxScanScreen
            self.inboxScanBubbles = inboxScanBubbles
            self.inboxReview = inboxReview
            self.inboxReviewMinutes = inboxReviewMinutes
        }

        /// After a meeting summary, add the action items that belong to "Me" to the inbox. Nothing is done with them without a click.
        package var meetingSuggestions = true
        /// Show the "From your meeting" bubble. Off skips only the bubble. The Inbox items and the notification are still added.
        package var meetingSuggestionBubbles = true
        /// The inbox scan: every `inboxScanMinutes` it reads the chat messages that are new and adds what the user committed to or needs to
        /// act on. Off by default, since each run sends text to an agent.
        package var inboxScan = false
        /// Minutes between two scans.
        package var inboxScanMinutes = Tasks.defaultInboxScanMinutes
        /// The scan also reads the text of the screen captures that are new. Needs screen capture to be on. Off by default.
        package var inboxScanScreen = false
        /// Show the bubble for items the scan added. Off skips only the bubble. The Inbox items and the notification are still added.
        package var inboxScanBubbles = true

        /// The inbox review: every `inboxReviewMinutes` an agent checks the open items at their source (GitHub, Jira, mail, calendar, ironpet's
        /// own jobs), resolves the ones that are settled, adds the current state to the rest and merges duplicates. Off by default, since
        /// each run sends item text to an agent that runs read-only commands with the user's own accounts.
        package var inboxReview = false
        /// Minutes between two reviews.
        package var inboxReviewMinutes = Tasks.defaultInboxReviewMinutes

        package static let defaultInboxScanMinutes = 30
        package static let inboxScanMinutesRange = 5...1440
        package static let defaultInboxReviewMinutes = 60
        package static let inboxReviewMinutesRange = 15...1440
    }

    /// Background jobs: work an agent hands off to its own agent session (`jobs_start`), each shown in the chat.
    package struct Jobs: Codable, Equatable {
        package init(maxRunning: Int = 3, permissionTimeoutMinutes: Int = 10, turnTimeoutMinutes: Int = 60, retentionDays: Int = 30) {
            self.maxRunning = maxRunning
            self.permissionTimeoutMinutes = permissionTimeoutMinutes
            self.turnTimeoutMinutes = turnTimeoutMinutes
            self.retentionDays = retentionDays
        }

        /// Finished jobs older than this many days are deleted at launch.
        package var retentionDays = 30
        package static let retentionDaysRange = 1...365

        /// Minutes a job's agent may run before ironpet stops it and marks the job failed.
        package var turnTimeoutMinutes = 60
        package static let turnTimeoutRange = 1...1440

        /// Minutes a permission request from a job or an automation's own session waits for an answer. After that the agent gets
        /// its reject option and the run records that the request timed out.
        package var permissionTimeoutMinutes = 10

        package static let permissionTimeoutRange = 1...1440

        /// Jobs running at once. A job started past this waits in line.
        package var maxRunning = 3

        package static let maxRunningRange = 1...5
    }

    /// After the user has been away for `reminders.idleResetMinutes`, one bubble sums up what happened meanwhile. Built from
    /// ironpet's own activity log and stores; nothing is sent anywhere, so it is on by default.
    package struct WelcomeBack: Codable, Equatable {
        package init(enabled: Bool = true) {
            self.enabled = enabled
        }

        package var enabled = true
    }

    package struct Integrations: Codable, Equatable {
        package init(
            cursorHooks: Bool = false,
            claudeHooks: Bool = false,
            hooks: [String: Bool] = [:],
            githubAlerts: Bool = false,
            shareMCPSignIns: Bool = false,
            trackAgents: Bool = true
        ) {
            self.cursorHooks = cursorHooks
            self.claudeHooks = claudeHooks
            self.hooks = hooks
            self.githubAlerts = githubAlerts
            self.shareMCPSignIns = shareMCPSignIns
            self.trackAgents = trackAgents
        }

        /// The device-level switch for watching coding agents. Off removes ironpet's hooks from every agent's config, ignores
        /// hook events and hides the Agents section on the Mac and the phone. The per-agent choices below are kept, so turning it
        /// back on restores them. On by default, so an install that predates the switch keeps tracking.
        package var trackAgents = true

        /// The agents whose hooks ironpet keeps installed: none while tracking is off, else the ones the user chose.
        package var activeAgents: [HookInstaller.Agent] {
            trackAgents ? HookInstaller.Agent.allCases.filter(watches) : []
        }

        /// Turns tracking on or off. Turning it on with no agent chosen yet chooses every agent in `found`, so the user does not
        /// have to tick them one by one; agents the user already chose stay as they are.
        package mutating func setTracking(_ on: Bool, found: [HookInstaller.Agent]) {
            trackAgents = on
            guard on, !HookInstaller.Agent.allCases.contains(where: watches) else { return }
            for agent in found { setWatches(true, agent) }
        }

        /// Status hooks in `~/.cursor/hooks.json`.
        package var cursorHooks = false
        /// Status hooks in `~/.claude/settings.json`.
        package var claudeHooks = false
        /// Watch switches for the other agents, by `HookInstaller.Agent` raw value (`"codex": true`).
        package var hooks: [String: Bool] = [:]
        /// Whether ironpet watches this agent. Cursor and Claude Code keep their own keys for older config files.
        package func watches(_ agent: HookInstaller.Agent) -> Bool {
            switch agent {
            case .cursor: return cursorHooks
            case .claude: return claudeHooks
            default: return hooks[agent.rawValue] ?? false
            }
        }

        package mutating func setWatches(_ on: Bool, _ agent: HookInstaller.Agent) {
            switch agent {
            case .cursor: cursorHooks = on
            case .claude: claudeHooks = on
            default: hooks[agent.rawValue] = on
            }
        }

        /// Poll every host `gh` is logged in to for PR, CI and review alerts.
        package var githubAlerts = false
        /// Copy cursor-agent MCP OAuth sign-ins between per-folder `mcp-auth.json` files before each chat.
        package var shareMCPSignIns = false
    }

    /// Chat with the pet from Telegram through the user's own bot. The bot token is not here; it lives in the
    /// Keychain (`TelegramToken`). Off by default: turning it on makes ironpet poll api.telegram.org.
    package struct Telegram: Codable, Equatable {
        package init(enabled: Bool = false, allowedUsers: [User] = []) {
            self.enabled = enabled
            self.allowedUsers = allowedUsers
        }

        package struct User: Codable, Equatable, Identifiable {
            package init(id: Int64, name: String, username: String? = nil) {
                self.id = id
                self.name = name
                self.username = username
            }

            package var id: Int64
            package var name: String
            package var username: String?
        }

        package var enabled = false
        /// Only messages from these Telegram user ids reach the chat.
        package var allowedUsers: [User] = []
    }

    /// Updates of the Mac app itself, through Sparkle (SPEC.md > Updates). A build made by `scripts/install.sh` ignores both switches.
    package struct Updates: Codable, Equatable {
        package init(checkAutomatically: Bool = true, installAutomatically: Bool = true) {
            self.checkAutomatically = checkAutomatically
            self.installAutomatically = installAutomatically
        }

        /// Ask the release feed once a day whether a newer published release exists. The request carries only the app and Sparkle
        /// versions in its User-Agent.
        package var checkAutomatically = true
        /// Download a newer release as soon as it is found. It installs when no agent turn, voice note or meeting is running,
        /// or when the user clicks the pet's update badge. Off: the user is asked before the download.
        package var installAutomatically = true
    }

    /// The remote API a paired phone reaches over the Wi-Fi or the tailnet. Off by default: turning it on opens an HTTPS listener on the chosen
    /// network address and a plain one on 127.0.0.1, and both answer only requests with a device token (see SECURITY.md).
    package struct Remote: Codable, Equatable {
        package init(
            enabled: Bool = false,
            port: Int = Remote.defaultPort,
            address: String = "",
            machineName: String = "",
            baseUrl: String = ""
        ) {
            self.enabled = enabled
            self.port = port
            self.address = address
            self.machineName = machineName
            self.baseUrl = baseUrl
        }

        package var enabled = false
        /// Port of both listeners. Outside the hook server's 47321-47340 range, which has no per-device tokens.
        package var port = Remote.defaultPort
        /// Where the paired device reaches this Mac. Empty picks the first address of the Network list, Tailscale first. Otherwise one
        /// address of that list, a custom IPv4 address, or the URL of the user's own front such as `https://mac.tailnet.ts.net`.
        package var address = ""
        /// The Mac's name in the Allow bubble and the device list. Empty uses the name from System Settings.
        package var machineName = ""
        /// Replaced by `address`. A value left in an older config.json moves to `address` when the config loads, and this is cleared.
        package var baseUrl = ""

        package static let defaultPort = 47380
        package static let portRange = 1024...65_535
        /// The hook server walks up from 47321 to find a free port. The remote API never takes one of these.
        package static let reservedPorts = 47_321...47_340
    }

    /// An extra app for the "Open sessions in" picker. Without `urlTemplate` the folder is opened with the app;
    /// `{cwd}` in a template becomes the percent-encoded folder path.
    package struct Editor: Codable, Equatable {
        package init(name: String, bundleId: String, urlTemplate: String? = nil) {
            self.name = name
            self.bundleId = bundleId
            self.urlTemplate = urlTemplate
        }

        package var name: String
        package var bundleId: String
        package var urlTemplate: String?
    }

    package struct Chat: Codable, Equatable {
        package init(
            background: String = "default",
            customImage: String? = nil,
            pasteAttachmentChars: Int = Chat.defaultPasteChars,
            pasteAttachmentLines: Int = Chat.defaultPasteLines,
            sessionRolloverMB: Int = Chat.defaultRolloverMB,
            sessionRetentionDays: Int = Chat.defaultRetentionDays
        ) {
            self.background = background
            self.customImage = customImage
            self.pasteAttachmentChars = pasteAttachmentChars
            self.pasteAttachmentLines = pasteAttachmentLines
            self.sessionRolloverMB = sessionRolloverMB
            self.sessionRetentionDays = sessionRetentionDays
        }

        /// `"default"` (plain), a built-in id such as `"paws"`, or `"custom"` for the image in `customImage`.
        package var background = "default"
        /// The program to run for an agent, by `AgentCatalog` id (`"claude": "/opt/bin/my-claude"`): a command name on the
        /// login-shell PATH or an absolute path. A missing or empty entry means the agent's own command.
        package var agentPrograms: [String: String] = [:]
        /// The model provider the built-in agent uses: `anthropic`, `openai` or `openrouter`. Its API key is in the Keychain.
        package var builtinProvider = BuiltinAgentProvider.defaultProvider.rawValue
        /// How the built-in agent authenticates with OpenAI: `apiKey` (Keychain API key) or `chatgpt` (Sign in with ChatGPT).
        package var builtinOpenAIAuth = BuiltinOpenAIAuth.defaultMethod.rawValue
        /// File name of the imported image in `~/.ironpet/backgrounds`.
        package var customImage: String?
        /// A paste over this many characters becomes a `pasted-text.txt` attachment.
        package var pasteAttachmentChars = Chat.defaultPasteChars
        /// A paste over this many lines becomes a `pasted-text.txt` attachment.
        package var pasteAttachmentLines = Chat.defaultPasteLines
        /// The chat moves to a fresh agent session when the agent's transcript file passes this many megabytes.
        package var sessionRolloverMB = Chat.defaultRolloverMB
        /// Transcripts of earlier agent sessions of a chat are deleted this many days after their last write.
        package var sessionRetentionDays = Chat.defaultRetentionDays

        package static let defaultRolloverMB = 50
        package static let defaultRetentionDays = 14
        package static let rolloverMBRange = 1...10_000
        package static let retentionDaysRange = 1...365
        package static let defaultPasteChars = 4_000
        package static let defaultPasteLines = 60
        package static let pasteCharsRange = 500...100_000
        package static let pasteLinesRange = 10...2_000
    }

    /// Ghost's memory: entity pages in `ironpet.db`. After a chat goes quiet, a background pass sends the new messages to the agent
    /// that already had them, which only answers, and ironpet saves the lasting facts it names as notes. On by default: nothing
    /// reaches a provider that did not have it, but each pass spends quota, so it has its own switch and Usage feature.
    package struct Memory: Codable, Equatable {
        package init(
            reflect: Bool = true,
            learnFromMeetings: Bool = true,
            reflectAgent: String? = nil,
            reflectModel: String? = nil,
            digestMinutes: Int = Memory.defaultDigestMinutes,
            reflectMaxNotes: Int = Memory.defaultReflectMaxNotes,
            reflectMaxInputChars: Int = Memory.defaultReflectMaxInputChars,
            reflectTimeoutSeconds: Int = Memory.defaultReflectTimeoutSeconds,
            recallBytesMe: Int = 4_000,
            recallBytesProject: Int = 6_000,
            recallBytesPeople: Int = 2_000,
            autoRecall: Bool = true,
            autoRecallTokens: Int = Memory.defaultAutoRecallTokens,
            learnFromScreen: Bool = false,
            maxClaimsPerEntity: Int = Memory.defaultMaxClaimsPerEntity,
            noteMaxLength: Int = 240
        ) {
            self.reflect = reflect
            self.learnFromMeetings = learnFromMeetings
            self.reflectAgent = reflectAgent
            self.reflectModel = reflectModel
            self.digestMinutes = digestMinutes
            self.reflectMaxNotes = reflectMaxNotes
            self.reflectMaxInputChars = reflectMaxInputChars
            self.reflectTimeoutSeconds = reflectTimeoutSeconds
            self.recallBytesMe = recallBytesMe
            self.recallBytesProject = recallBytesProject
            self.recallBytesPeople = recallBytesPeople
            self.autoRecall = autoRecall
            self.autoRecallTokens = autoRecallTokens
            self.learnFromScreen = learnFromScreen
            self.maxClaimsPerEntity = maxClaimsPerEntity
            self.noteMaxLength = noteMaxLength
        }

        /// "Learn from chats": chat threads and automation answers.
        package var reflect = true
        /// "Learn from meetings": meeting summaries. A config.json from before this key takes the value of `reflect` (`Config.load`).
        package var learnFromMeetings = true
        /// nil: each chat is read by its own agent, a meeting summary by the summary agent and an automation's answer by the agent
        /// that ran it. An ACP agent id: only text that went to that agent is read, by it.
        package var reflectAgent: String?
        /// nil: the agent's cheap model when it has one (`cheapModels`), else its default. Only used with `reflectAgent` set, since a
        /// model id means nothing to another agent.
        package var reflectModel: String?
        /// The digest reads what is new in chats, meetings and tasks this often (and the screen, when `learnFromScreen` is on).
        package var digestMinutes = Memory.defaultDigestMinutes
        /// Most notes one learning pass may save from a chat, meeting or automation answer.
        package var reflectMaxNotes = Memory.defaultReflectMaxNotes
        /// Characters of a chat, meeting summary or automation answer that a learning pass reads. The newest part is kept.
        package var reflectMaxInputChars = Memory.defaultReflectMaxInputChars
        /// Seconds a learning pass waits for its agent before it gives up and tries again later.
        package var reflectTimeoutSeconds = Memory.defaultReflectTimeoutSeconds
        /// Characters of notes that go into the chat's context, per file: about the user, about the project, and about people.
        package var recallBytesMe = 4_000
        package var recallBytesProject = 6_000
        package var recallBytesPeople = 2_000
        /// Automatically recall relevant memory claims before each user chat turn and inject them into the prompt sent to the agent.
        package var autoRecall = true
        /// Token budget for automatic pre-turn memory recall. `0` disables injection.
        package var autoRecallTokens = Memory.defaultAutoRecallTokens
        /// Off: the digest also reads the text of the user's screen captures, and only sends it to the agent the user picked for the digest.
        package var learnFromScreen = false
        /// A page with more valid claims than this is merged by the digest: the oldest unpinned facts are combined into fewer ones.
        package var maxClaimsPerEntity = Memory.defaultMaxClaimsPerEntity
        /// Most characters one memory note may have.
        package var noteMaxLength = 240

        package static let defaultReflectMaxNotes = 8
        package static let defaultReflectMaxInputChars = 24_000
        package static let defaultReflectTimeoutSeconds = 180
        package static let defaultAutoRecallTokens = 400
        package static let reflectMaxNotesRange = 1...20
        package static let reflectMaxInputCharsRange = 2_000...200_000
        package static let reflectTimeoutSecondsRange = 30...1_800
        package static let recallBytesRange = 500...50_000
        package static let autoRecallTokensRange = 0...2_000
        package static let digestMinutesRange = 15...1_440
        package static let maxClaimsPerEntityRange = 10...200
        package static let noteMaxLengthRange = 40...2_000

        /// Agents whose adapter offers a clearly cheap model in every session. Claude Code's `haiku` is its own alias for its
        /// smallest model. The others either list no models or only parameterized ones with no cheap tier, so they use their default.
        package static let cheapModels = ["claude": "haiku"]
        package static let defaultDigestMinutes = 60
        package static let defaultMaxClaimsPerEntity = 30

        /// True when any of the three learning switches is on. Page merges, the re-sort and the cleanup run only then.
        package var learnsAnything: Bool { reflect || learnFromMeetings || learnFromScreen }

        /// Who reads text that `source` already had, and with which model. Nil when a set `reflectAgent` is another agent, so the
        /// text is skipped rather than sent to a provider that did not have it.
        package func reader(for source: String) -> (agent: String, model: String?)? {
            if let reflectAgent {
                guard reflectAgent == source else { return nil }
                return (reflectAgent, reflectModel ?? Self.cheapModels[reflectAgent])
            }
            return (source, Self.cheapModels[source])
        }
    }

    /// Who writes the reply drafts of the reply shortcut, and the daily writing rule learning job, which resolve the same way.
    package struct ReplyDraft: Codable, Equatable {
        package init(agent: String? = nil, model: String? = nil, myNames: [String] = []) {
            self.agent = agent
            self.model = model
            self.myNames = myNames
        }

        /// Names the user goes by in chat apps, such as a Slack display name. They add to the Mac account's full name, which is always used.
        package var myNames: [String] = []

        /// nil: the agent of the active chat. An ACP agent id: that agent writes the drafts.
        package var agent: String?
        /// nil: the agent's cheap model when it has one (`Memory.cheapModels`), else its default. `defaultModel`: the agent's own
        /// default. Any other value is a model id for the agent that writes the draft.
        package var model: String?

        package static let defaultModel = "default"

        /// The agent and model that write a draft when the active chat's agent is `chatAgent`.
        package func reader(chatAgent: String) -> ReflectionReader {
            let agent = self.agent ?? chatAgent
            switch model {
            case nil: return ReflectionReader(agent: agent, model: Memory.cheapModels[agent])
            case Self.defaultModel?: return ReflectionReader(agent: agent, model: nil)
            case let id?: return ReflectionReader(agent: agent, model: id)
            }
        }
    }

    /// The ironpet window (chat, agents, tasks and the other sections).
    package struct Window: Codable, Equatable {
        /// Preset text sizes for the Mac ironpet window. `medium` keeps the app's baseline sizes.
        package enum TextSize: String, Codable, CaseIterable, Equatable, Sendable, Identifiable {
            case small, medium, large, extraLarge

            package var id: String { rawValue }

            package var label: String {
                switch self {
                case .small: return "Small"
                case .medium: return "Medium"
                case .large: return "Large"
                case .extraLarge: return "Extra Large"
                }
            }

            package var scale: Double {
                switch self {
                case .small: return 0.9
                case .medium: return 1.0
                case .large: return 1.15
                case .extraLarge: return 1.3
                }
            }

            package var canIncrease: Bool { self != .extraLarge }
            package var canDecrease: Bool { self != .small }

            package var larger: TextSize {
                let all = Self.allCases
                guard let index = all.firstIndex(of: self), index + 1 < all.count else { return self }
                return all[index + 1]
            }

            package var smaller: TextSize {
                let all = Self.allCases
                guard let index = all.firstIndex(of: self), index > 0 else { return self }
                return all[index - 1]
            }
        }

        /// How big the pet is drawn, as a share of its 192 by 208 sprite cell. Medium is the size the pet always had on the Mac.
        package enum PetSize: String, Codable, CaseIterable, Equatable, Sendable, Identifiable {
            case small, medium, large

            package var id: String { rawValue }

            package var label: String {
                switch self {
                case .small: return "Small"
                case .medium: return "Medium"
                case .large: return "Large"
                }
            }

            /// The share of the sprite cell the pet window covers. The desktop app uses the same three numbers.
            package var scale: Double {
                switch self {
                case .small: return 0.48
                case .medium: return 0.6
                case .large: return 0.75
                }
            }
        }

        package init(autoHide: Bool = false, keepOnTop: Bool = true, showPet: Bool = true,
                     appearance: String = Window.systemAppearance,
                     textSize: String = Window.defaultTextSize, sidebarCollapsed: Bool = false,
                     petSize: String = Window.defaultPetSize) {
            self.autoHide = autoHide
            self.keepOnTop = keepOnTop
            self.showPet = showPet
            self.appearance = appearance
            self.textSize = textSize
            self.sidebarCollapsed = sidebarCollapsed
            self.petSize = petSize
        }

        /// Hide the window when another app becomes active, and bring it back when ironpet is activated again.
        /// Off by default: the window then stays as it is today.
        package var autoHide = false
        /// Keep the pet and its speech bubbles above other apps' windows. On by default. Off, they are normal windows:
        /// other apps can cover them and they stay on their own Space. The chat window is always a normal window.
        package var keepOnTop = true
        /// Show the floating pet window(s) on screen. On by default. Off enters menu bar mode: the pets are hidden,
        /// IronPet shows a menu bar icon and stays in the Dock and Cmd+Tab.
        package var showPet = true
        /// `"system"` (follow macOS), `"light"` or `"dark"`. Applied to the whole app, so the pet, its bubbles and the windows follow.
        package var appearance = Window.systemAppearance
        /// `"small"`, `"medium"`, `"large"` or `"extraLarge"`. Scales text in the Mac ironpet window.
        package var textSize = Window.defaultTextSize
        /// Whether the desktop sidebar is collapsed to icons only.
        package var sidebarCollapsed = false
        /// `"small"`, `"medium"` or `"large"`. The size of the pet on screen. Kept per computer.
        package var petSize = Window.defaultPetSize

        package var resolvedTextSize: TextSize { TextSize(rawValue: textSize) ?? .medium }
        package var resolvedPetSize: PetSize { PetSize(rawValue: petSize) ?? .medium }

        package static let systemAppearance = "system"
        package static let appearances = [systemAppearance, "light", "dark"]
        package static let defaultTextSize = TextSize.medium.rawValue
        package static let textSizes = TextSize.allCases.map(\.rawValue)
        package static let defaultPetSize = PetSize.medium.rawValue
        package static let petSizes = PetSize.allCases.map(\.rawValue)
    }

    package var pet = Pet()
    package var chat = Chat()
    package var window = Window()
    /// `"auto"` (the app that started the agent) or the bundle id of a fixed app.
    package var openIn = "auto"
    package var editors: [Editor] = []
    package var hotkeys = Hotkeys()
    /// Keyboard shortcuts other than the global ones in `hotkeys`, by catalogue id (see `KeyboardShortcuts`). Only the ones the user
    /// changed. An empty string turns a shortcut off.
    package var shortcuts: [String: String] = [:]
    package var reminders = Reminders()
    package var nudges = Nudges()
    package var integrations = Integrations()
    package var automations = Automations()
    package var skills = Skills()
    package var terminal = Terminal()
    package var tasks = Tasks()
    package var jobs = Jobs()
    package var welcomeBack = WelcomeBack()
    package var voice = Voice()
    package var speech = Speech()
    package var voiceMode = VoiceMode()
    package var meetings = Meetings()
    package var telegram = Telegram()
    package var screenCapture = ScreenCapture()
    package var review = Review()
    package var desktopControl = DesktopControl()
    package var memory = Memory()
    package var replyDraft = ReplyDraft()
    package var journal = Journal()
    package var remote = Remote()
    package var updates = Updates()
    /// The saved API keys by id and title, and which key each feature uses. The values live in the secret store.
    package var apiKeys = APIKeyList()
    /// Whether the first-run onboarding has been completed.
    package var onboardingDone = false

    package static let file = Paths.root.appendingPathComponent("config.json")

    /// Settings that have no value until set, so the encoded defaults leave them out. `SettingsAPI.patch` accepts these.
    package static let optionalKeys: Set<String> = ["pet.sprite", "pet.origin", "meetings.summaryModel", "chat.customImage", "memory.reflectAgent", "memory.reflectModel", "replyDraft.agent", "replyDraft.model", "desktopControl.speech"]

    /// Reads the file, laying it over the defaults. An unreadable or invalid file gives the defaults plus an error.
    /// What a Windows or Linux host starts with when its config does not name a voice provider. A host with a voice key keeps the voice
    /// server, as every config file did before the on-device models existed. A host with no voice key runs speech on its own computer
    /// with Whisper Small and Supertonic-3, and nothing is downloaded until the person asks for it. A file that names a provider, or a
    /// model, keeps what it names. The Mac and the iPhone never pass this, so their defaults stay as they are.
    package static func hostVoiceDefaults(_ user: [String: Any], voiceKeyIsSet: () -> Bool) -> [String: Any] {
        var user = user
        var voice = user["voice"] as? [String: Any] ?? [:]
        guard voice["provider"] == nil, !voiceKeyIsSet() else { return user }
        voice["provider"] = VoiceProvider.onDevice.rawValue
        if voice["transcriptionModel"] == nil { voice["transcriptionModel"] = SpeechModelID.whisperSmall.rawValue }
        user["voice"] = voice
        var speech = user["speech"] as? [String: Any] ?? [:]
        if speech["onDeviceModel"] == nil { speech["onDeviceModel"] = SpeechModelID.supertonic3.rawValue }
        user["speech"] = speech
        return user
    }

    package static func load(from file: URL = Config.file, hostVoiceKeyIsSet: (() -> Bool)? = nil) -> (config: Config, error: String?) {
        func withHostDefaults(_ user: [String: Any]) -> [String: Any] {
            guard let hostVoiceKeyIsSet else { return user }
            return hostVoiceDefaults(user, voiceKeyIsSet: hostVoiceKeyIsSet)
        }
        do {
            // A missing file is an empty one on a host, so its defaults apply. The Mac has none and keeps the plain defaults.
            var user: [String: Any] = [:]
            if let data = try? Data(contentsOf: file) {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return (Config(), "config.json must contain a JSON object")
                }
                user = object
            } else if hostVoiceKeyIsSet == nil {
                return (Config(), nil)
            }
            let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as! [String: Any]
            let merged = try JSONSerialization.data(withJSONObject: merge(withHostDefaults(migrated(user)), over: defaults))
            return (try JSONDecoder().decode(Config.self, from: merged).sanitized(), nil)
        } catch {
            NSLog("ironpet: ignoring invalid \(file.path): \(error)")
            return (Config(), "config.json is invalid, using defaults: \(Self.describe(error))")
        }
    }

    /// Writes the config. With `keepingUnknownKeysOf`, a key the file holds that neither this config nor that previous one encodes
    /// stays in the file, at the top level and nested. That is a setting a newer build wrote. A key the previous config encoded and this one
    /// does not (an optional set back to nil, a removed map entry) is dropped. Arrays are replaced, not merged.
    package func save(to file: URL = Config.file, keepingUnknownKeysOf previous: Config? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = try encoder.encode(self)
        if let previous { data = ConfigFileMerge.keepingUnknownKeys(of: file, in: data, previous: try encoder.encode(previous)) }
        try data.write(to: file, options: .atomic)
    }

    /// The config with every value clamped into its range and every text trimmed. Loading and every change go through it.
    package func sanitized() -> Config {
        var c = self
        c.terminal.windowsShell = c.terminal.windowsShell.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !["powershell", "cmd"].contains(c.terminal.windowsShell) { c.terminal.windowsShell = Terminal.defaultWindowsShell }
        c.pet.name = c.pet.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.pet.name.isEmpty { c.pet.name = Pet().name }
        if let origin = c.pet.origin, !origin.isFinite { c.pet.origin = nil }
        c.pet.agentOrigins = c.pet.agentOrigins.filter { !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.value.isFinite }
        for path in [\Reminders.water, \Reminders.stretch, \Reminders.eyes] {
            c.reminders[keyPath: path].minutes = max(1, c.reminders[keyPath: path].minutes)
        }
        if c.chat.background != ChatBackground.defaultID, c.chat.background != ChatBackground.customID,
           ChatBackground.builtIn(c.chat.background) == nil {
            c.chat.background = ChatBackground.defaultID
        }
        // A file name only: a hand-edited "../x" must not read or delete anything outside the backgrounds folder.
        if let file = c.chat.customImage {
            let name = (file as NSString).lastPathComponent
            c.chat.customImage = name.isEmpty || name.hasPrefix(".") ? nil : name
        }
        if c.chat.background == ChatBackground.customID, c.chat.customImage == nil { c.chat.background = ChatBackground.defaultID }
        c.chat.builtinProvider = BuiltinAgentProvider.resolve(c.chat.builtinProvider).rawValue
        c.chat.builtinOpenAIAuth = BuiltinOpenAIAuth.resolve(c.chat.builtinOpenAIAuth).rawValue
        c.chat.agentPrograms = c.chat.agentPrograms.compactMapValues { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        c.chat.pasteAttachmentChars = min(Chat.pasteCharsRange.upperBound, max(Chat.pasteCharsRange.lowerBound, c.chat.pasteAttachmentChars))
        c.chat.pasteAttachmentLines = min(Chat.pasteLinesRange.upperBound, max(Chat.pasteLinesRange.lowerBound, c.chat.pasteAttachmentLines))
        c.chat.sessionRolloverMB = min(Chat.rolloverMBRange.upperBound, max(Chat.rolloverMBRange.lowerBound, c.chat.sessionRolloverMB))
        c.chat.sessionRetentionDays = min(Chat.retentionDaysRange.upperBound, max(Chat.retentionDaysRange.lowerBound, c.chat.sessionRetentionDays))
        if !Window.appearances.contains(c.window.appearance) { c.window.appearance = Window.systemAppearance }
        if !Window.textSizes.contains(c.window.textSize) { c.window.textSize = Window.defaultTextSize }
        if !Window.petSizes.contains(c.window.petSize) { c.window.petSize = Window.defaultPetSize }
        c.openIn = c.openIn.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.openIn.isEmpty { c.openIn = Config().openIn }
        c.editors = c.editors.filter { !$0.name.isEmpty && !$0.bundleId.isEmpty }
        c.nudges.workHours = c.nudges.workHours.sanitized()
        c.apiKeys = c.apiKeys.sanitized()
        c.reminders.idleResetMinutes = max(1, c.reminders.idleResetMinutes)
        c.reminders.snoozeMinutes = max(1, c.reminders.snoozeMinutes)
        c.automations.logRetentionDays = min(365, max(1, c.automations.logRetentionDays))
        c.jobs.maxRunning = min(Jobs.maxRunningRange.upperBound, max(Jobs.maxRunningRange.lowerBound, c.jobs.maxRunning))
        c.jobs.permissionTimeoutMinutes = min(Jobs.permissionTimeoutRange.upperBound, max(Jobs.permissionTimeoutRange.lowerBound, c.jobs.permissionTimeoutMinutes))
        c.jobs.turnTimeoutMinutes = min(Jobs.turnTimeoutRange.upperBound, max(Jobs.turnTimeoutRange.lowerBound, c.jobs.turnTimeoutMinutes))
        c.memory.reflectMaxNotes = min(Memory.reflectMaxNotesRange.upperBound, max(Memory.reflectMaxNotesRange.lowerBound, c.memory.reflectMaxNotes))
        c.memory.reflectMaxInputChars = min(Memory.reflectMaxInputCharsRange.upperBound, max(Memory.reflectMaxInputCharsRange.lowerBound, c.memory.reflectMaxInputChars))
        c.memory.reflectTimeoutSeconds = min(Memory.reflectTimeoutSecondsRange.upperBound, max(Memory.reflectTimeoutSecondsRange.lowerBound, c.memory.reflectTimeoutSeconds))
        func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int { min(range.upperBound, max(range.lowerBound, value)) }
        c.memory.recallBytesMe = clamp(c.memory.recallBytesMe, Memory.recallBytesRange)
        c.memory.recallBytesProject = clamp(c.memory.recallBytesProject, Memory.recallBytesRange)
        c.memory.recallBytesPeople = clamp(c.memory.recallBytesPeople, Memory.recallBytesRange)
        c.memory.autoRecallTokens = clamp(c.memory.autoRecallTokens, Memory.autoRecallTokensRange)
        c.memory.digestMinutes = clamp(c.memory.digestMinutes, Memory.digestMinutesRange)
        c.tasks.inboxScanMinutes = clamp(c.tasks.inboxScanMinutes, Tasks.inboxScanMinutesRange)
        c.tasks.inboxReviewMinutes = clamp(c.tasks.inboxReviewMinutes, Tasks.inboxReviewMinutesRange)
        c.memory.maxClaimsPerEntity = clamp(c.memory.maxClaimsPerEntity, Memory.maxClaimsPerEntityRange)
        c.memory.noteMaxLength = clamp(c.memory.noteMaxLength, Memory.noteMaxLengthRange)
        c.jobs.retentionDays = clamp(c.jobs.retentionDays, Jobs.retentionDaysRange)
        c.automations.ownRunLimit = clamp(c.automations.ownRunLimit, Automations.ownRunLimitRange)
        c.automations.keptThreads = clamp(c.automations.keptThreads, Automations.keptThreadsRange)
        c.automations.runTimeoutSeconds = clamp(c.automations.runTimeoutSeconds, Automations.runTimeoutSecondsRange)
        c.meetings.transcriptCharacters = clamp(c.meetings.transcriptCharacters, Meetings.transcriptCharactersRange)
        c.voice.baseUrl = c.voice.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        c.voice.model = c.voice.model.trimmingCharacters(in: .whitespacesAndNewlines)
        c.speech.model = c.speech.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.speech.model.isEmpty { c.speech.model = Speech.defaultModel }
        c.speech.voice = c.speech.voice.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.speech.voice.isEmpty { c.speech.voice = Speech.defaultVoice }
        c.speech.speed = c.speech.speed.isFinite
            ? min(Speech.speedRange.upperBound, max(Speech.speedRange.lowerBound, c.speech.speed)) : Speech.defaultSpeed
        if c.hotkeys.voiceMode == Hotkeys.previousVoiceMode { c.hotkeys.voiceMode = Hotkeys.defaultVoiceMode }
        c.shortcuts = KeyboardShortcuts.sanitized(c.shortcuts)
        c.voiceMode.silenceSeconds = min(VoiceMode.silenceRange.upperBound, max(VoiceMode.silenceRange.lowerBound, c.voiceMode.silenceSeconds))
        c.voiceMode.endPauseSeconds = c.voiceMode.endPauseSeconds.isFinite
            ? min(VoiceMode.endPauseRange.upperBound, max(VoiceMode.endPauseRange.lowerBound, c.voiceMode.endPauseSeconds)) : VoiceMode.defaultEndPauseSeconds
        c.desktopControl.agentEndPauseSeconds = c.desktopControl.agentEndPauseSeconds.isFinite
            ? min(DesktopControl.agentEndPauseRange.upperBound, max(DesktopControl.agentEndPauseRange.lowerBound, c.desktopControl.agentEndPauseSeconds))
            : DesktopControl.defaultAgentEndPauseSeconds
        c.desktopControl.agentModel = c.desktopControl.agentModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let interrupts = DesktopInterruptWords.resolve(stopEntries: c.desktopControl.stopWords, waitEntries: c.desktopControl.waitWords).lists
        c.desktopControl.stopWords = interrupts.stop
        c.desktopControl.waitWords = interrupts.wait
        c.desktopControl.agentEffort = min(c.desktopControl.agentEffort, c.desktopControl.agentEffortMax)
        if c.meetings.summaryModel?.trimmingCharacters(in: .whitespaces).isEmpty == true { c.meetings.summaryModel = nil }
        c.meetings.ignoredMicApps = MicIgnoreList.normalized(c.meetings.ignoredMicApps)
        c.screenCapture.retentionDays = min(365, max(1, c.screenCapture.retentionDays))
        c.journal.retentionDays = min(Journal.retentionDaysRange.upperBound, max(Journal.retentionDaysRange.lowerBound, c.journal.retentionDays))
        c.review = c.review.normalized()
        c.memory.reflectAgent = c.memory.reflectAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.memory.reflectAgent?.isEmpty == true { c.memory.reflectAgent = nil }
        c.memory.reflectModel = c.memory.reflectModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.memory.reflectModel?.isEmpty == true || c.memory.reflectAgent == nil { c.memory.reflectModel = nil }
        c.replyDraft.agent = c.replyDraft.agent?.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.replyDraft.agent?.isEmpty == true { c.replyDraft.agent = nil }
        c.replyDraft.model = c.replyDraft.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.replyDraft.model?.isEmpty == true { c.replyDraft.model = nil }
        c.replyDraft.myNames = c.replyDraft.myNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !Remote.portRange.contains(c.remote.port) || Remote.reservedPorts.contains(c.remote.port) { c.remote.port = Remote.defaultPort }
        c.remote.baseUrl = c.remote.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.remote.address.trimmingCharacters(in: .whitespaces).isEmpty { c.remote.address = c.remote.baseUrl }
        c.remote.baseUrl = ""
        c.remote.address = c.remote.address.trimmingCharacters(in: .whitespacesAndNewlines)
        while c.remote.address.hasSuffix("/") { c.remote.address.removeLast() }
        c.remote.machineName = String(c.remote.machineName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        return c
    }

    /// Keys added after a file was written that take an older key's value instead of the default. Meetings used to be read under
    /// `memory.reflect`, so a file without `memory.learnFromMeetings` keeps the choice the user made for both.
    static func migrated(_ user: [String: Any]) -> [String: Any] {
        var user = user
        // The Act while I talk setting is gone, and every saved file holds the old default end pause of 0.9 s. A file that still has the
        // setting is from before the change: it loses the key, and a pause left at 0.9 s follows the new default. Another value is the
        // user's choice and stays. Once the key is gone this does not run again, so a 0.9 s chosen later is kept.
        if var desktop = user["desktopControl"] as? [String: Any], desktop["actWhileTalking"] != nil {
            desktop["actWhileTalking"] = nil
            if let pause = (desktop["agentEndPauseSeconds"] as? NSNumber)?.doubleValue, abs(pause - 0.9) < 1e-9 { desktop["agentEndPauseSeconds"] = nil }
            user["desktopControl"] = desktop
        }
        guard var memory = user["memory"] as? [String: Any], memory["learnFromMeetings"] == nil, let reflect = memory["reflect"] as? Bool else {
            return user
        }
        var result = user
        memory["learnFromMeetings"] = reflect
        result["memory"] = memory
        return result
    }

    package static func merge(_ user: [String: Any], over base: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in user {
            if let nested = value as? [String: Any], let baseNested = base[key] as? [String: Any] {
                result[key] = merge(nested, over: baseNested)
            } else {
                result[key] = value
            }
        }
        return result
    }

    package static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
             DecodingError.dataCorrupted(let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
        default:
            return error.localizedDescription
        }
    }
}

/// The live config for the UI. Picks up hand edits to the file within a couple of seconds.
@MainActor
package final class ConfigStore {
    package static let shared = ConfigStore()

    /// Fires before `config` or `error` change.
    package let changes = ChangeSignal()
    package private(set) var config: Config {
        willSet { changes.send() }
        didSet {
            apiKeyMirror.set(config.apiKeys)
            if persists { PetName.set(config.pet.name) }
            if config != oldValue { events?.publish(.settingsChanged) }
        }
    }
    /// The key list for readers off the main actor (`APIKeys.value(for:)`). It follows `config`.
    package nonisolated let apiKeyMirror = APIKeyMirror()
    /// Where changes are published for API clients.
    package weak var events: APIEventBus?
    package private(set) var error: String? { willSet { changes.send() } }
    private var stamp: Date?
    /// The file poll. Its interval is 2 s times `PowerState.multiplier`.
    private var poll: RepeatingJob?

    /// False for a store that only lives in memory (tests, previews): it never reads or writes `config.json`.
    private let persists: Bool
    private let file: URL
    /// Keeps keys of `config.json` that this build does not know when it saves. The server turns it on, so a setting a newer app wrote
    /// survives. Off for the Mac app, which writes the file as it always did.
    package var keepsUnknownKeys: Bool

    /// Set by a Windows or Linux host: whether the voice key is stored, which decides the voice provider of a config that names none.
    /// Setting it loads the file again with that rule.
    package var hostVoiceKeyIsSet: (() -> Bool)? {
        didSet { reload() }
    }

    private convenience init() { self.init(file: Config.file) }

    /// A store over `file`, for the shared one and for tests.
    package init(file: URL, keepsUnknownKeys: Bool = false) {
        persists = true
        self.file = file
        self.keepsUnknownKeys = keepsUnknownKeys
        (config, error) = Config.load(from: file)
        apiKeyMirror.set(config.apiKeys)
        PetName.set(config.pet.name)
        stamp = Self.modificationDate(file)
        poll = RepeatingJob(BackgroundJobs.configPoll) { [weak self] in self?.reloadIfChanged() }
        poll?.start()
    }

    /// A store that keeps `config` in memory only, with the file poll running so a test sees its interval. The poll reads nothing.
    package init(memory config: Config, polling power: PowerState, clock: JobClock) {
        persists = false
        file = Config.file
        keepsUnknownKeys = false
        self.config = config.sanitized()
        apiKeyMirror.set(self.config.apiKeys)
        poll = RepeatingJob(BackgroundJobs.configPoll, power: power, clock: clock) { [weak self] in self?.reloadIfChanged() }
        poll?.start()
    }

    /// The delay before the next file poll, nil when the store does not poll.
    package var pollInterval: TimeInterval? { poll?.interval }

    /// A store that keeps `config` in memory only.
    package init(memory config: Config) {
        persists = false
        file = Config.file
        keepsUnknownKeys = false
        self.config = config.sanitized()
        apiKeyMirror.set(self.config.apiKeys)
    }

    /// For `--render-previews`: uses `config` in memory only, never saves it, and stops watching the file.
    package func usePreview(_ config: Config) {
        poll?.stop()
        self.config = config
        error = nil
    }

    /// Applies `change`, clamps the result like loading does, and saves it. Every client's change takes this path.
    package func update(_ change: (inout Config) -> Void) {
        var next = config
        change(&next)
        next = next.sanitized()
        guard next != config else { return }
        guard persists else { config = next; return }
        if error != nil, FileManager.default.fileExists(atPath: file.path) {
            // The file on disk didn't parse; keep the user's hand edits before replacing it.
            let backup = file.deletingPathExtension().appendingPathExtension("invalid.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: file, to: backup)
        }
        do {
            try next.save(to: file, keepingUnknownKeysOf: keepsUnknownKeys ? config : nil)
            error = nil
        } catch {
            self.error = "Could not save config.json: \(error.localizedDescription)"
        }
        config = next
        stamp = Self.modificationDate(file)
    }

    package func reloadIfChanged() {
        guard persists else { return }
        let current = Self.modificationDate(file)
        guard current != stamp else { return }
        reload()
    }

    package func reload() {
        guard persists else { return }
        stamp = Self.modificationDate(file)
        let (loaded, loadError) = Config.load(from: file, hostVoiceKeyIsSet: hostVoiceKeyIsSet)
        error = loadError
        if loaded != config { config = loaded }
    }

    private static func modificationDate(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }
}

#if canImport(Combine)

extension ConfigStore: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
