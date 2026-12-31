import Foundation
import IronPetKit

/// Single-source-of-truth schema, strict validation, and approval policy over `Config` for the `settings_*` MCP tools.
///
/// Settings are discovered dynamically by walking the encoded `Config` JSON tree and overlaying descriptions, ranges, and
/// allowed values from `Config`'s own constants and `CaseIterable` enums. Any new `Config` key automatically appears in
/// `settings_list` and `settings_get` without extra wiring.
package enum SettingsCatalog {
    /// Metadata describing one `Config` setting.
    package struct Meta: Equatable, Sendable {
        package var description: String
        package var type: String?
        package var allowedValues: [String]?
        package var min: Double?
        package var max: Double?
        package var nullable: Bool = false
        package var readOnly: Bool = false
        package var requiresApprovalNote: String?

        package init(
            description: String,
            type: String? = nil,
            allowedValues: [String]? = nil,
            min: Double? = nil,
            max: Double? = nil,
            nullable: Bool = false,
            readOnly: Bool = false,
            requiresApprovalNote: String? = nil
        ) {
            self.description = description
            self.type = type
            self.allowedValues = allowedValues
            self.min = min
            self.max = max
            self.nullable = nullable
            self.readOnly = readOnly
            self.requiresApprovalNote = requiresApprovalNote
        }
    }

    /// Optional keys that `JSONEncoder` omits when `nil` in `Config()`.
    package static let optionalKeys: Set<String> = Config.optionalKeys.union([
        "desktopControl.speech",
        "desktopControl.flameHome",
    ])

    /// Keys whose JSON values are dictionaries or lists treated as atomic leaf settings (not recursed into).
    private static let leafObjectKeys: Set<String> = [
        "pet.origin",
        "pet.agentOrigins",
        "shortcuts",
        "chat.agentPrograms",
        "integrations.hooks",
        "desktopControl.speech",
        "desktopControl.flameHome",
    ]

    /// Top-level `Config` keys handled by dedicated read-only sections instead of raw `Config` fields.
    package static let excludedConfigSections: Set<String> = ["apiKeys"]

    /// Read-only sections managed by Settings outside `config.json`.
    package static let nonConfigSections: [String] = [
        "speakers",
        "apiKeys",
        "permissions",
        "connections",
        "writingStyle",
        "prompts",
        "desktopTriggers",
    ]

    /// Human-readable one-line descriptions for top-level sections.
    package static let sectionDescriptions: [String: String] = [
        "pet": "Pet name, custom sprite sheet, and saved screen positions.",
        "chat": "Chat appearance, built-in agent provider, agent program overrides, paste limits, and session retention.",
        "window": "Main ironpet window behavior, appearance, text size, and sidebar state.",
        "general": "Top-level general settings (openIn, editors, shortcuts, onboarding).",
        "hotkeys": "Global keyboard shortcuts (empty string disables a shortcut).",
        "reminders": "Break reminder intervals, idle reset, and snooze duration.",
        "nudges": "Proactive vs. quiet nudge mode and work-hours window.",
        "integrations": "Coding-agent status hooks, GitHub alerts, and MCP sign-in sharing.",
        "automations": "Automation log retention, auto-fix, auto-approve, and run timeouts.",
        "skills": "Automatic installation and updating of bundled agent skills.",
        "tasks": "Inbox suggestions from meetings, periodic inbox scans, and inbox review.",
        "jobs": "Background job concurrency, permission timeout, turn timeout, and retention.",
        "welcomeBack": "Welcome-back summary bubble after being away.",
        "voice": "Voice notes transcription provider, server URL, model, hold-to-talk, and filler-word cleanup.",
        "speech": "Spoken replies model, voice, speed, and on-device TTS engine.",
        "voiceMode": "Spoken conversation silence timeout, end-of-message pause, job updates, and wake phrase.",
        "meetings": "Meeting transcription, summaries, call offers, room suggestions, and speaker recognition.",
        "telegram": "Telegram bot bridge switch and allowed Telegram users (bot token lives in Keychain).",
        "screenCapture": "Accessibility screen capture, OCR fallback, retention, and excluded apps.",
        "review": "Weekly time review schedule and project classification rules.",
        "desktopControl": "Desktop control switch and desktop agent model, companion, limits, interrupts, and end pause.",
        "memory": "The pet's entity memory learning switches, recall budgets, and claim limits.",
        "replyDraft": "Reply draft agent, model, and user display names in chat apps.",
        "journal": "Hourly/daily activity journal switch and retention.",
        "remote": "Remote API server for paired phones and Macs.",
        "updates": "Automatic app update checks and installs.",
        "speakers": "Known speakers for meeting recognition (names and speech duration only; biometric voiceprints stay encrypted).",
        "apiKeys": "Saved API key titles and feature assignments (secret values are stored in Keychain and never returned).",
        "permissions": "macOS system permission statuses (read-only; grant in System Settings or Settings → Permissions).",
        "connections": "Composio OAuth/API-key connection status and connected apps (read-only).",
        "writingStyle": "Writing style rules applied to reply drafts (read-only).",
        "prompts": "Built-in prompts ironpet sends on its own (read-only).",
        "desktopTriggers": "Voice trigger rules for the desktop agent (read-only).",
    ]

    /// Metadata for known `Config` leaf keys. Any `Config` key not listed here still appears in `settings_list`
    /// and `settings_get` with its live value and inferred JSON type.
    package static let metadata: [String: Meta] = [
        // Top-level general
        "openIn": Meta(description: "App to open watched sessions in: \"auto\" or a bundle identifier."),
        "editors": Meta(description: "Extra editor apps for the \"Open sessions in\" picker."),
        "shortcuts": Meta(description: "Customized in-app keyboard shortcuts by shortcut id (empty string disables)."),
        "onboardingDone": Meta(description: "Whether first-run onboarding has been completed."),

        // Pet
        "pet.name": Meta(description: "The pet's display name. Must not be empty."),
        "pet.sprite": Meta(description: "Optional path to a custom sprite sheet image.", type: "string", nullable: true),
        "pet.origin": Meta(description: "Saved screen origin {x, y} of the default pet window.", type: "object", nullable: true),
        "pet.agentOrigins": Meta(description: "Saved screen origins of additional agent pets, keyed by agent id."),

        // Chat
        "chat.background": Meta(description: "Chat backdrop id: \"default\", a built-in pattern id, or \"custom\"."),
        "chat.customImage": Meta(description: "File name of the custom background image in ~/.ironpet/backgrounds.", type: "string", nullable: true),
        "chat.agentPrograms": Meta(
            description: "Custom executable command or path per agent id.",
            requiresApprovalNote: "Adding or changing an agent executable asks for user approval."
        ),
        "chat.builtinProvider": Meta(
            description: "Model provider for the built-in agent.",
            allowedValues: BuiltinAgentProvider.allCases.map(\.rawValue)
        ),
        "chat.builtinOpenAIAuth": Meta(
            description: "Authentication method for OpenAI in the built-in agent.",
            allowedValues: BuiltinOpenAIAuth.allCases.map(\.rawValue)
        ),
        "chat.pasteAttachmentChars": Meta(
            description: "Character threshold above which pasted text becomes a file attachment.",
            min: Double(Config.Chat.pasteCharsRange.lowerBound),
            max: Double(Config.Chat.pasteCharsRange.upperBound)
        ),
        "chat.pasteAttachmentLines": Meta(
            description: "Line threshold above which pasted text becomes a file attachment.",
            min: Double(Config.Chat.pasteLinesRange.lowerBound),
            max: Double(Config.Chat.pasteLinesRange.upperBound)
        ),
        "chat.sessionRolloverMB": Meta(
            description: "Transcript file size in MB after which chat starts a fresh agent session.",
            min: Double(Config.Chat.rolloverMBRange.lowerBound),
            max: Double(Config.Chat.rolloverMBRange.upperBound)
        ),
        "chat.sessionRetentionDays": Meta(
            description: "Days to keep transcripts of earlier chat sessions before deleting.",
            min: Double(Config.Chat.retentionDaysRange.lowerBound),
            max: Double(Config.Chat.retentionDaysRange.upperBound)
        ),

        // Window
        "window.autoHide": Meta(description: "Hide the ironpet window when another app becomes active."),
        "window.keepOnTop": Meta(description: "Keep the pet and speech bubbles above other apps' windows."),
        "window.showPet": Meta(description: "Show the pet on screen. Off hides the pet and shows a menu bar icon instead; IronPet stays in the Dock and Cmd+Tab."),
        "window.appearance": Meta(
            description: "Color appearance for the app.",
            allowedValues: Config.Window.appearances
        ),
        "window.textSize": Meta(
            description: "Text size preset for the Mac ironpet window.",
            allowedValues: Config.Window.textSizes
        ),
        "window.petSize": Meta(
            description: "How big the pet is on screen: small (0.48), medium (0.6) or large (0.75) of its sprite cell.",
            allowedValues: Config.Window.petSizes
        ),
        "window.sidebarCollapsed": Meta(description: "Whether the main window sidebar is collapsed to icons only."),

        // Hotkeys
        "hotkeys.chat": Meta(description: "Global shortcut to open/toggle chat (empty disables)."),
        "hotkeys.captureWindow": Meta(description: "Global shortcut to ask about the front window (empty disables)."),
        "hotkeys.captureRegion": Meta(description: "Global shortcut to ask about a screen region (empty disables)."),
        "hotkeys.voice": Meta(description: "Global shortcut to record a voice note (empty disables)."),
        "hotkeys.meeting": Meta(description: "Global shortcut to start or stop a meeting recording (empty disables)."),
        "hotkeys.voiceMode": Meta(description: "Global shortcut to record one spoken message to chat (empty disables)."),
        "hotkeys.copyVersion": Meta(description: "Global shortcut to copy app version and commit (empty disables)."),
        "hotkeys.dictation": Meta(description: "Global shortcut to dictate into the focused text field (empty disables)."),
        "hotkeys.replyDraft": Meta(description: "Global shortcut to draft a reply for the frontmost conversation (empty disables)."),
        "hotkeys.desktopAgent": Meta(description: "Global shortcut to talk to the desktop agent (empty disables)."),

        // Reminders
        "reminders.paused": Meta(description: "Legacy flag kept for config compatibility."),
        "reminders.water.enabled": Meta(description: "Whether the water break reminder is enabled."),
        "reminders.water.minutes": Meta(description: "Minutes between water break reminders.", type: "number", min: 1),
        "reminders.stretch.enabled": Meta(description: "Whether the stretch break reminder is enabled."),
        "reminders.stretch.minutes": Meta(description: "Minutes between stretch break reminders.", type: "number", min: 1),
        "reminders.eyes.enabled": Meta(description: "Whether the eye break reminder is enabled."),
        "reminders.eyes.minutes": Meta(description: "Minutes between eye break reminders.", type: "number", min: 1),
        "reminders.idleResetMinutes": Meta(description: "Minutes of keyboard/mouse idle time that resets reminders and triggers welcome-back.", type: "number", min: 1),
        "reminders.snoozeMinutes": Meta(description: "Minutes a snoozed reminder waits before firing again.", type: "number", min: 1),

        // Nudges
        "nudges.mode": Meta(
            description: "Whether optional bubbles are shown proactively or held back in quiet mode.",
            allowedValues: Config.Nudges.Mode.allCases.map(\.rawValue)
        ),
        "nudges.workHours.enabled": Meta(description: "Only show optional nudges and reminders during work hours."),
        "nudges.workHours.start": Meta(description: "Work hours start time in 24-hour HH:mm format."),
        "nudges.workHours.end": Meta(description: "Work hours end time in 24-hour HH:mm format."),
        "nudges.workHours.weekdays": Meta(
            description: "Weekdays included in work hours (sun, mon, tue, wed, thu, fri, sat).",
            allowedValues: Config.Nudges.WorkHours.dayNames
        ),

        // Integrations
        "integrations.trackAgents": Meta(
            description: "Master switch for watching coding-agent sessions via hooks.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "integrations.cursorHooks": Meta(
            description: "Install status hooks in ~/.cursor/hooks.json.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "integrations.claudeHooks": Meta(
            description: "Install status hooks in ~/.claude/settings.json.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "integrations.hooks": Meta(
            description: "Per-agent hook switches keyed by agent id.",
            requiresApprovalNote: "Enabling a hook asks for user approval."
        ),
        "integrations.githubAlerts": Meta(
            description: "Poll GitHub via gh CLI for PR, CI, and review alerts.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "integrations.shareMCPSignIns": Meta(
            description: "Copy cursor-agent MCP OAuth sign-ins between per-folder mcp-auth.json files.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),

        // Automations
        "automations.logRetentionDays": Meta(description: "Days to keep automation execution logs.", min: 1, max: 365),
        "automations.autoFix": Meta(description: "Send automation failures to chat so the agent can fix them."),
        "automations.autoApprove": Meta(
            description: "Approve agent-written commands, scripts, and prompts without asking.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "automations.autoApproveBubbles": Meta(description: "Show the \"Auto-approved\" bubble when an automation is auto-approved."),
        "automations.ownRunLimit": Meta(
            description: "Runs before an automation's own agent thread starts a fresh thread.",
            min: Double(Config.Automations.ownRunLimitRange.lowerBound),
            max: Double(Config.Automations.ownRunLimitRange.upperBound)
        ),
        "automations.keptThreads": Meta(
            description: "Number of agent threads kept per automation.",
            min: Double(Config.Automations.keptThreadsRange.lowerBound),
            max: Double(Config.Automations.keptThreadsRange.upperBound)
        ),
        "automations.runTimeoutSeconds": Meta(
            description: "Maximum seconds an automation's agent run may take before stopping.",
            min: Double(Config.Automations.runTimeoutSecondsRange.lowerBound),
            max: Double(Config.Automations.runTimeoutSecondsRange.upperBound)
        ),

        // Skills
        "skills.autoUpdate": Meta(description: "Automatically install and update bundled skills for detected agents."),

        // Tasks
        "tasks.meetingSuggestions": Meta(description: "Add \"Me\" action items from meeting summaries to the inbox."),
        "tasks.meetingSuggestionBubbles": Meta(description: "Show a bubble when meeting action items are added to the inbox."),
        "tasks.inboxScan": Meta(description: "Periodically scan new chat messages for commitments and inbox items."),
        "tasks.inboxScanMinutes": Meta(
            description: "Minutes between periodic inbox scans.",
            min: Double(Config.Tasks.inboxScanMinutesRange.lowerBound),
            max: Double(Config.Tasks.inboxScanMinutesRange.upperBound)
        ),
        "tasks.inboxScanScreen": Meta(
            description: "Include new screen captures in periodic inbox scans.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "tasks.inboxScanBubbles": Meta(description: "Show a bubble when inbox scan adds items."),
        "tasks.inboxReview": Meta(description: "Periodically review open inbox items against their sources."),
        "tasks.inboxReviewMinutes": Meta(
            description: "Minutes between periodic inbox reviews.",
            min: Double(Config.Tasks.inboxReviewMinutesRange.lowerBound),
            max: Double(Config.Tasks.inboxReviewMinutesRange.upperBound)
        ),

        // Jobs
        "jobs.maxRunning": Meta(
            description: "Maximum number of background jobs running concurrently.",
            min: Double(Config.Jobs.maxRunningRange.lowerBound),
            max: Double(Config.Jobs.maxRunningRange.upperBound)
        ),
        "jobs.permissionTimeoutMinutes": Meta(
            description: "Minutes a background job waits for a permission response before timing out.",
            min: Double(Config.Jobs.permissionTimeoutRange.lowerBound),
            max: Double(Config.Jobs.permissionTimeoutRange.upperBound)
        ),
        "jobs.turnTimeoutMinutes": Meta(
            description: "Minutes a background job's agent turn may run before stopping.",
            min: Double(Config.Jobs.turnTimeoutRange.lowerBound),
            max: Double(Config.Jobs.turnTimeoutRange.upperBound)
        ),
        "jobs.retentionDays": Meta(
            description: "Days to keep finished background jobs before deleting at launch.",
            min: Double(Config.Jobs.retentionDaysRange.lowerBound),
            max: Double(Config.Jobs.retentionDaysRange.upperBound)
        ),

        // Welcome back
        "welcomeBack.enabled": Meta(description: "Show a welcome-back summary bubble after being away."),

        // Voice
        "voice.enabled": Meta(
            description: "Enable voice notes and voice transcription.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "voice.baseUrl": Meta(
            description: "Base URL of the OpenAI-compatible transcription/speech server.",
            requiresApprovalNote: "Changing the voice server URL asks for user approval."
        ),
        "voice.model": Meta(description: "Model name sent to the transcription server."),
        "voice.holdToTalk": Meta(description: "Hold shortcut to record and release to transcribe; off toggles on press."),
        "voice.provider": Meta(
            description: "Where voice transcription runs: remote server or on-device.",
            allowedValues: VoiceProvider.allCases.map(\.rawValue)
        ),
        "voice.transcriptionModel": Meta(
            description: "On-device speech-to-text model.",
            allowedValues: SpeechModelCatalog.all.filter { $0.kind == .transcription }.map(\.id.rawValue)
        ),
        "voice.removeFillerWords": Meta(description: "Strip filler words (\"um\", \"uh\") and stutters from final transcripts."),

        // Speech
        "speech.model": Meta(description: "Text-to-speech model sent to the speech server."),
        "speech.voice": Meta(description: "Voice identifier for spoken replies (e.g. \"am_puck\", \"nova\")."),
        "speech.speed": Meta(
            description: "Playback speed multiplier for spoken replies.",
            type: "number",
            min: Config.Speech.speedRange.lowerBound,
            max: Config.Speech.speedRange.upperBound
        ),
        "speech.onDeviceModel": Meta(
            description: "On-device text-to-speech model.",
            allowedValues: SpeechModelCatalog.all.filter { $0.kind == .speech }.map(\.id.rawValue)
        ),

        // Voice mode
        "voiceMode.silenceSeconds": Meta(
            description: "Seconds of silence before voice mode stops listening.",
            min: Double(Config.VoiceMode.silenceRange.lowerBound),
            max: Double(Config.VoiceMode.silenceRange.upperBound)
        ),
        "voiceMode.endPauseSeconds": Meta(
            description: "Seconds of pause after speech before sending a spoken message.",
            type: "number",
            min: Config.VoiceMode.endPauseRange.lowerBound,
            max: Config.VoiceMode.endPauseRange.upperBound
        ),
        "voiceMode.speakJobUpdates": Meta(description: "Read background job updates aloud during spoken conversations."),
        "voiceMode.wakeWord": Meta(
            description: "Keep microphone open to start voice mode with \"Hey <pet name>\".",
            requiresApprovalNote: "Enabling asks for user approval."
        ),

        // Meetings
        "meetings.enabled": Meta(
            description: "Enable meeting recording and transcription.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "meetings.lastApp": Meta(description: "Bundle id of the last recorded call app, or \"all\" for all system audio."),
        "meetings.summaryAgent": Meta(description: "ACP agent id used to summarize meeting transcripts."),
        "meetings.summaryModel": Meta(description: "Optional model override for meeting summaries.", type: "string", nullable: true),
        "meetings.autoSummary": Meta(description: "Automatically summarize a meeting once its transcript finishes."),
        "meetings.offerToRecordCalls": Meta(description: "Offer to record when another app uses the microphone for a call."),
        "meetings.suggestRoomRecordings": Meta(description: "Suggest in-room recordings before calendar events with a location."),
        "meetings.ignoredMicApps": Meta(description: "Bundle id prefixes of apps ignored for call detection."),
        "meetings.recogniseSpeakers": Meta(
            description: "Diarize and recognize known speakers in meetings using local voiceprints.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "meetings.transcriptCharacters": Meta(
            description: "Maximum trailing transcript characters passed to the summary agent.",
            min: Double(Config.Meetings.transcriptCharactersRange.lowerBound),
            max: Double(Config.Meetings.transcriptCharactersRange.upperBound)
        ),

        // Telegram
        "telegram.enabled": Meta(
            description: "Poll Telegram for messages to the configured bot.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "telegram.allowedUsers": Meta(
            description: "Telegram users allowed to message the chat.",
            requiresApprovalNote: "Changing allowed users asks for user approval."
        ),

        // Screen capture
        "screenCapture.enabled": Meta(
            description: "Read frontmost window text via Accessibility into local ironpet.db.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "screenCapture.ocr": Meta(
            description: "Use on-device Vision OCR on screenshots for windows without Accessibility text.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "screenCapture.retentionDays": Meta(description: "Days to keep screen captures before deleting.", min: 1, max: 365),
        "screenCapture.excludedApps": Meta(
            description: "Bundle ids or names of apps never captured or operated.",
            requiresApprovalNote: "Removing an excluded app asks for user approval."
        ),

        // Review
        "review.enabled": Meta(description: "Enable the weekly time review."),
        "review.weekday": Meta(description: "Day of week for the weekly review (1 = Sunday .. 7 = Saturday).", min: 1, max: 7),
        "review.hour": Meta(description: "Hour of day (0..23) for the weekly review.", min: 0, max: 23),
        "review.minute": Meta(description: "Minute of hour (0..59) for the weekly review.", min: 0, max: 59),
        "review.projectRules": Meta(description: "URL/app pattern rules that classify time under projects."),

        // Desktop control
        "desktopControl.enabled": Meta(
            description: "Allow agents and the desktop helper to read and operate other apps via Accessibility.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "desktopControl.agentEndPauseSeconds": Meta(
            description: "Seconds of silence before the desktop agent sends a finished spoken sentence.",
            type: "number",
            min: Config.DesktopControl.agentEndPauseRange.lowerBound,
            max: Config.DesktopControl.agentEndPauseRange.upperBound
        ),
        "desktopControl.agentProvider": Meta(
            description: "Model provider for the desktop agent.",
            allowedValues: DesktopAgentProvider.allCases.map(\.rawValue)
        ),
        "desktopControl.agentModel": Meta(description: "Model name override for the desktop agent (empty uses provider default)."),
        "desktopControl.speech": Meta(
            description: "Optional speech-to-text configuration for the desktop agent.",
            type: "object",
            nullable: true,
            requiresApprovalNote: "Changing the desktop speech configuration asks for user approval."
        ),
        "desktopControl.companion": Meta(
            description: "Shape of the desktop helper companion beside the pet.",
            allowedValues: Config.DesktopCompanion.allCases.map(\.rawValue)
        ),
        "desktopControl.elementList": Meta(description: "Send the Accessibility element list alongside screenshots to the desktop agent."),
        "desktopControl.taskLimit.enabled": Meta(
            description: "Stop a desktop agent task when estimated cost reaches the dollar limit.",
            requiresApprovalNote: "Turning off the money limit asks for user approval."
        ),
        "desktopControl.taskLimit.dollars": Meta(
            description: "Estimated cost limit in USD per desktop agent task.",
            type: "number",
            min: 0.01,
            max: DesktopTaskLimit.maxDollars,
            requiresApprovalNote: "Raising the money limit asks for user approval."
        ),
        "desktopControl.showStatusLabel": Meta(description: "Show status words under the desktop helper companion."),
        "desktopControl.speakReplies": Meta(description: "Read desktop helper notices and handed-over replies aloud."),
        "desktopControl.showTaskTime": Meta(description: "Show elapsed task time on the desktop helper chip."),
        "desktopControl.flameHome": Meta(description: "Saved resting position of the desktop helper companion.", type: "object", nullable: true),
        "desktopControl.saveFramesFolder": Meta(
            description: "Troubleshooting folder where the desktop helper saves screenshots sent to its model (empty disables).",
            requiresApprovalNote: "Setting a frame-saving folder asks for user approval."
        ),
        "desktopControl.stopWords": Meta(description: "Spoken words/phrases that immediately stop a running desktop task."),
        "desktopControl.waitWords": Meta(description: "Spoken words/phrases that pause a running desktop task."),
        "desktopControl.agentEffort": Meta(
            description: "Starting reasoning effort level for the desktop agent.",
            allowedValues: DesktopEffortLevel.allCases.map(\.rawValue)
        ),
        "desktopControl.agentEffortMax": Meta(
            description: "Highest reasoning effort level the desktop agent may escalate to.",
            allowedValues: DesktopEffortLevel.allCases.map(\.rawValue)
        ),
        "desktopControl.wakeWord": Meta(
            description: "Keep microphone open to start the desktop agent with \"Hey <companion>\".",
            requiresApprovalNote: "Enabling asks for user approval."
        ),

        // Memory
        "memory.reflect": Meta(description: "Learn lasting facts from chat threads and automation answers."),
        "memory.learnFromMeetings": Meta(description: "Learn lasting facts from meeting summaries."),
        "memory.reflectAgent": Meta(description: "Optional ACP agent id restricted to running memory reflection.", type: "string", nullable: true),
        "memory.reflectModel": Meta(description: "Optional model override for memory reflection.", type: "string", nullable: true),
        "memory.digestMinutes": Meta(
            description: "Minutes between memory digest passes.",
            min: Double(Config.Memory.digestMinutesRange.lowerBound),
            max: Double(Config.Memory.digestMinutesRange.upperBound)
        ),
        "memory.reflectMaxNotes": Meta(
            description: "Maximum notes saved in one memory reflection pass.",
            min: Double(Config.Memory.reflectMaxNotesRange.lowerBound),
            max: Double(Config.Memory.reflectMaxNotesRange.upperBound)
        ),
        "memory.reflectMaxInputChars": Meta(
            description: "Maximum characters read by one memory reflection pass.",
            min: Double(Config.Memory.reflectMaxInputCharsRange.lowerBound),
            max: Double(Config.Memory.reflectMaxInputCharsRange.upperBound)
        ),
        "memory.reflectTimeoutSeconds": Meta(
            description: "Seconds a memory reflection pass waits before timing out.",
            min: Double(Config.Memory.reflectTimeoutSecondsRange.lowerBound),
            max: Double(Config.Memory.reflectTimeoutSecondsRange.upperBound)
        ),
        "memory.recallBytesMe": Meta(
            description: "Character budget for \"About me\" memory notes injected into chat.",
            min: Double(Config.Memory.recallBytesRange.lowerBound),
            max: Double(Config.Memory.recallBytesRange.upperBound)
        ),
        "memory.recallBytesProject": Meta(
            description: "Character budget for project memory notes injected into chat.",
            min: Double(Config.Memory.recallBytesRange.lowerBound),
            max: Double(Config.Memory.recallBytesRange.upperBound)
        ),
        "memory.recallBytesPeople": Meta(
            description: "Character budget for people memory notes injected into chat.",
            min: Double(Config.Memory.recallBytesRange.lowerBound),
            max: Double(Config.Memory.recallBytesRange.upperBound)
        ),
        "memory.autoRecall": Meta(description: "Automatically recall relevant memory claims before each chat turn."),
        "memory.autoRecallTokens": Meta(
            description: "Token budget for automatic pre-turn memory recall (0 disables).",
            min: Double(Config.Memory.autoRecallTokensRange.lowerBound),
            max: Double(Config.Memory.autoRecallTokensRange.upperBound)
        ),
        "memory.learnFromScreen": Meta(
            description: "Include screen capture text in memory digest passes.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "memory.maxClaimsPerEntity": Meta(
            description: "Maximum valid claims on an entity page before the digest merges older ones.",
            min: Double(Config.Memory.maxClaimsPerEntityRange.lowerBound),
            max: Double(Config.Memory.maxClaimsPerEntityRange.upperBound)
        ),
        "memory.noteMaxLength": Meta(
            description: "Maximum characters allowed in a single memory note.",
            min: Double(Config.Memory.noteMaxLengthRange.lowerBound),
            max: Double(Config.Memory.noteMaxLengthRange.upperBound)
        ),

        // Reply draft
        "replyDraft.agent": Meta(description: "Optional ACP agent id used for reply drafts (null uses active chat agent).", type: "string", nullable: true),
        "replyDraft.model": Meta(description: "Optional model id for reply drafts (null uses cheapest, \"default\" uses agent default).", type: "string", nullable: true),
        "replyDraft.myNames": Meta(description: "Additional display names you go by in chat apps for reply drafts."),

        // Journal
        "journal.enabled": Meta(description: "Enable hourly and end-of-day activity journal entries."),
        "journal.retentionDays": Meta(
            description: "Days to keep journal entries before deleting.",
            min: Double(Config.Journal.retentionDaysRange.lowerBound),
            max: Double(Config.Journal.retentionDaysRange.upperBound)
        ),

        // Remote
        "remote.enabled": Meta(
            description: "Enable the HTTPS remote API server for paired phones and Macs.",
            requiresApprovalNote: "Enabling asks for user approval."
        ),
        "remote.port": Meta(
            description: "Port for the remote API server (1024..65535, excluding reserved 47321..47340).",
            min: Double(Config.Remote.portRange.lowerBound),
            max: Double(Config.Remote.portRange.upperBound)
        ),
        "remote.address": Meta(description: "Network address or front URL paired devices use to reach this Mac."),
        "remote.machineName": Meta(description: "Display name for this Mac on paired devices (empty uses System Settings name)."),
        "remote.baseUrl": Meta(description: "Legacy alias replaced by remote.address.", readOnly: true),

        // Updates
        "updates.checkAutomatically": Meta(description: "Check daily for newer ironpet releases via Sparkle."),
        "updates.installAutomatically": Meta(description: "Automatically download and install newer releases when idle."),
    ]

    // MARK: - Dynamic Config Walking

    /// Encodes `config` into a plain JSON object.
    package static func encodeObject(_ config: Config) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(config),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object
    }

    /// Walks `config` and returns every leaf setting path mapped to its current value (or `NSNull()` for unset optional keys).
    package static func flatten(_ config: Config) -> [String: Any] {
        let encoded = encodeObject(config)
        var leaves: [String: Any] = [:]
        walk(encoded, prefix: "", into: &leaves)
        for key in optionalKeys where leaves[key] == nil {
            leaves[key] = NSNull()
        }
        return leaves
    }

    private static func walk(_ object: [String: Any], prefix: String, into leaves: inout [String: Any]) {
        for (key, value) in object {
            let path = prefix.isEmpty ? key : "\(prefix).\(key)"
            if prefix.isEmpty, excludedConfigSections.contains(key) { continue }
            if let nested = value as? [String: Any], !leafObjectKeys.contains(path) {
                walk(nested, prefix: path, into: &leaves)
            } else {
                leaves[path] = value
            }
        }
    }

    /// Which top-level section a dotted key belongs to.
    package static func section(for key: String) -> String {
        guard let dot = key.firstIndex(of: ".") else { return "general" }
        return String(key[..<dot])
    }

    /// Builds the descriptor dictionary for one `Config` leaf setting.
    package static func describeSetting(key: String, value: Any, defaultValue: Any) -> [String: Any] {
        let meta = metadata[key]
        var entry: [String: Any] = [
            "key": key,
            "section": section(for: key),
            "value": value,
            "default": defaultValue,
            "type": meta?.type ?? inferredType(of: value, fallback: defaultValue),
            "description": meta?.description ?? "Setting \(key) in config.json.",
        ]
        if let allowed = meta?.allowedValues { entry["allowedValues"] = allowed }
        if let min = meta?.min { entry["min"] = min }
        if let max = meta?.max { entry["max"] = max }
        if meta?.nullable == true || optionalKeys.contains(key) { entry["nullable"] = true }
        if meta?.readOnly == true { entry["readOnly"] = true }
        if let note = meta?.requiresApprovalNote { entry["approval"] = note }
        return entry
    }

    // MARK: - Strict Validation

    /// Validates a proposed value for `key` against `current` config, returning the decoded next `Config` or throwing `APIError.invalid`.
    /// Unlike `Config.load()`, this never silently clamps out-of-range numbers or invalid strings: invalid values fail and change nothing.
    package static func validate(key: String, value: Any, current: Config) throws -> Config {
        let sectionName = section(for: key)
        if key == "apiKeys" || key.hasPrefix("apiKeys.") {
            throw APIError.invalid("API keys are managed in Settings → API keys and cannot be read or modified by agents.")
        }
        if nonConfigSections.contains(key) || nonConfigSections.contains(sectionName) {
            if key == "speakers" || key.hasPrefix("speakers.") {
                throw APIError.invalid("Use settings_speakers_list, settings_speakers_rename, or settings_speakers_forget for known speakers.")
            }
            throw APIError.invalid("\"\(key)\" is read-only and cannot be changed with settings_set.")
        }

        let currentLeaves = flatten(current)
        guard currentLeaves[key] != nil else {
            throw APIError.invalid("\"\(key)\" is not a setting.")
        }
        if metadata[key]?.readOnly == true {
            throw APIError.invalid("\"\(key)\" is read-only.")
        }

        let meta = metadata[key]
        let defaultLeaves = flatten(Config())
        let isNull = value is NSNull

        if !isNull {
            let expectedType = meta?.type ?? inferredType(of: defaultLeaves[key] ?? NSNull(), fallback: currentLeaves[key] ?? NSNull())
            try validateType(key: key, value: value, expected: expectedType)
            try validateConstraints(key: key, value: value, meta: meta, current: current)
        } else if meta?.nullable != true && !optionalKeys.contains(key) {
            // Non-nullable keys treat null as "restore default" via merge patch, matching SettingsAPI.patch.
        }

        // Replace the target leaf directly (never merging into leaf objects like shortcuts or agentPrograms) and decode strictly.
        let currentObj = encodeObject(current)
        let defaultObj = encodeObject(Config())
        let parts = key.split(separator: ".").map(String.init)
        let merged = setLeaf(parts: parts[...], value: value, in: currentObj, defaults: defaultObj)
        guard JSONSerialization.isValidJSONObject(merged) else {
            throw APIError.invalid("Invalid JSON value for \(key).")
        }
        let decoded: Config
        do {
            decoded = try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: merged))
        } catch {
            throw APIError.invalid(Config.describe(error))
        }
        return decoded.sanitized()
    }

    private static func validateType(key: String, value: Any, expected: String) throws {
        switch expected {
        case "boolean":
            guard isJSONBool(value) else { throw APIError.invalid("\(key) must be a boolean (true or false).") }
        case "integer":
            guard let num = numericValue(value), num.isFinite, num.rounded() == num else {
                throw APIError.invalid("\(key) must be an integer.")
            }
        case "number":
            guard let num = numericValue(value), num.isFinite else {
                throw APIError.invalid("\(key) must be a number.")
            }
        case "string":
            guard value is String else { throw APIError.invalid("\(key) must be a string.") }
        case "array":
            guard value is [Any] else { throw APIError.invalid("\(key) must be an array.") }
        case "object":
            guard value is [String: Any] else { throw APIError.invalid("\(key) must be a JSON object.") }
        default:
            break
        }
    }

    private static func validateConstraints(key: String, value: Any, meta: Meta?, current: Config) throws {
        if let num = numericValue(value) {
            if let min = meta?.min, num < min {
                throw APIError.invalid("\(key) must be at least \(formatNumber(min)).")
            }
            if let max = meta?.max, num > max {
                throw APIError.invalid("\(key) must be at most \(formatNumber(max)).")
            }
        }

        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let allowed = meta?.allowedValues, !allowed.contains(str) {
                throw APIError.invalid("Invalid value \"\(str)\" for \(key). Allowed values: \(allowed.joined(separator: ", ")).")
            }
            switch key {
            case "pet.name", "openIn", "speech.model", "speech.voice":
                if trimmed.isEmpty { throw APIError.invalid("\(key) cannot be empty.") }
            case "chat.background":
                if str != ChatBackground.defaultID && str != ChatBackground.customID && ChatBackground.builtIn(str) == nil {
                    throw APIError.invalid("Unknown chat background \"\(str)\".")
                }
                if str == ChatBackground.customID && current.chat.customImage == nil {
                    throw APIError.invalid("Cannot set chat.background to \"custom\" without chat.customImage.")
                }
            case "nudges.workHours.start":
                guard Config.Nudges.WorkHours.minutes(str) != nil else {
                    throw APIError.invalid("nudges.workHours.start must be in 24-hour HH:mm format (e.g. \"09:00\").")
                }
                if str == current.nudges.workHours.end {
                    throw APIError.invalid("nudges.workHours.start cannot equal nudges.workHours.end.")
                }
            case "nudges.workHours.end":
                guard Config.Nudges.WorkHours.minutes(str) != nil else {
                    throw APIError.invalid("nudges.workHours.end must be in 24-hour HH:mm format (e.g. \"18:00\").")
                }
                if str == current.nudges.workHours.start {
                    throw APIError.invalid("nudges.workHours.end cannot equal nudges.workHours.start.")
                }
            case "desktopControl.agentEffort":
                if let level = DesktopEffortLevel(rawValue: str), level > current.desktopControl.agentEffortMax {
                    throw APIError.invalid("desktopControl.agentEffort (\(str)) cannot exceed desktopControl.agentEffortMax (\(current.desktopControl.agentEffortMax.rawValue)).")
                }
            case "chat.customImage":
                if trimmed.isEmpty || trimmed.contains("/") || trimmed.contains("\\") || trimmed.hasPrefix(".") {
                    throw APIError.invalid("chat.customImage must be a plain file name in ~/.ironpet/backgrounds (no path separators or leading dot).")
                }
            case "memory.reflectModel":
                if !trimmed.isEmpty, current.memory.reflectAgent == nil {
                    throw APIError.invalid("Set memory.reflectAgent before setting memory.reflectModel.")
                }
            case "remote.machineName":
                if trimmed.count > 60 {
                    throw APIError.invalid("remote.machineName must be at most 60 characters.")
                }
            default:
                break
            }
        }

        if key == "desktopControl.speech", let dict = value as? [String: Any] {
            let allowedKeys: Set<String> = ["provider", "baseUrl", "model"]
            if let unknown = dict.keys.sorted().first(where: { !allowedKeys.contains($0) }) {
                throw APIError.invalid("Unknown key \"\(unknown)\" in desktopControl.speech. Allowed keys: provider, baseUrl, model.")
            }
            if let rawProvider = dict["provider"] {
                guard let providerStr = rawProvider as? String, VoiceProvider(rawValue: providerStr) != nil else {
                    let allowed = VoiceProvider.allCases.map(\.rawValue).joined(separator: ", ")
                    throw APIError.invalid("desktopControl.speech.provider must be one of: \(allowed).")
                }
            }
            if let rawBase = dict["baseUrl"], !(rawBase is String) {
                throw APIError.invalid("desktopControl.speech.baseUrl must be a string.")
            }
            if let rawModel = dict["model"], !(rawModel is String) {
                throw APIError.invalid("desktopControl.speech.model must be a string.")
            }
        }

        if key == "pet.origin", let dict = value as? [String: Any] {
            let allowedKeys: Set<String> = ["x", "y"]
            if let unknown = dict.keys.sorted().first(where: { !allowedKeys.contains($0) }) {
                throw APIError.invalid("Unknown key \"\(unknown)\" in pet.origin. Allowed keys: x, y.")
            }
            guard let x = dict["x"].flatMap(numericValue), x.isFinite, let y = dict["y"].flatMap(numericValue), y.isFinite else {
                throw APIError.invalid("pet.origin.x and y must be finite numbers.")
            }
        }

        if key == "desktopControl.flameHome", let dict = value as? [String: Any] {
            let allowedKeys: Set<String> = ["displayID", "x", "y"]
            if let unknown = dict.keys.sorted().first(where: { !allowedKeys.contains($0) }) {
                throw APIError.invalid("Unknown key \"\(unknown)\" in desktopControl.flameHome. Allowed keys: displayID, x, y.")
            }
            guard let displayID = dict["displayID"] as? String, !displayID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw APIError.invalid("desktopControl.flameHome.displayID must be a non-empty string.")
            }
            guard let x = dict["x"].flatMap(numericValue), x.isFinite, let y = dict["y"].flatMap(numericValue), y.isFinite else {
                throw APIError.invalid("desktopControl.flameHome.x and y must be finite numbers.")
            }
        }

        if key == "remote.port", let num = numericValue(value) {
            let port = Int(num)
            if Config.Remote.reservedPorts.contains(port) {
                throw APIError.invalid("remote.port cannot be in the reserved hook server range \(Config.Remote.reservedPorts.lowerBound)...\(Config.Remote.reservedPorts.upperBound).")
            }
        }

        if key == "nudges.workHours.weekdays", let list = value as? [Any] {
            let strings = try list.map { item -> String in
                guard let s = item as? String else { throw APIError.invalid("nudges.workHours.weekdays must contain weekday strings.") }
                return s.lowercased()
            }
            if let bad = strings.first(where: { !Config.Nudges.WorkHours.dayNames.contains($0) }) {
                throw APIError.invalid("Invalid weekday \"\(bad)\". Allowed values: \(Config.Nudges.WorkHours.dayNames.joined(separator: ", ")).")
            }
        }
    }

    // MARK: - Approval Policy

    /// Returns a `DesktopApproval` when changing `key` from `current` to `next` requires the user's explicit approval in a bubble.
    package static func approvalNeeded(key: String, current: Config, next: Config) -> DesktopApproval? {
        switch key {
        case "screenCapture.enabled" where !current.screenCapture.enabled && next.screenCapture.enabled:
            return DesktopApproval(
                title: "Turn on Screen capture?",
                detail: "An agent wants to turn on screen capture, which reads the text of your frontmost window into ironpet.db."
            )
        case "screenCapture.ocr" where !current.screenCapture.ocr && next.screenCapture.ocr:
            return DesktopApproval(
                title: "Turn on Screenshot OCR?",
                detail: "An agent wants to turn on screenshot OCR fallback for windows without Accessibility text."
            )
        case "desktopControl.enabled" where !current.desktopControl.enabled && next.desktopControl.enabled:
            return DesktopApproval(
                title: "Turn on Desktop control?",
                detail: "An agent wants to turn on Desktop control, allowing agents to read and operate other apps on your Mac."
            )
        case "desktopControl.wakeWord" where !current.desktopControl.wakeWord && next.desktopControl.wakeWord:
            return DesktopApproval(
                title: "Turn on desktop wake phrase?",
                detail: "An agent wants to turn on the desktop wake phrase, which keeps your microphone open."
            )
        case "voice.enabled" where !current.voice.enabled && next.voice.enabled:
            return DesktopApproval(
                title: "Turn on Voice notes?",
                detail: "An agent wants to turn on Voice notes, which allows microphone recording and transcription."
            )
        case "voiceMode.wakeWord" where !current.voiceMode.wakeWord && next.voiceMode.wakeWord:
            return DesktopApproval(
                title: "Turn on voice mode wake phrase?",
                detail: "An agent wants to turn on the voice mode wake phrase, which keeps your microphone open."
            )
        case "integrations.shareMCPSignIns" where !current.integrations.shareMCPSignIns && next.integrations.shareMCPSignIns:
            return DesktopApproval(
                title: "Turn on MCP sign-in sharing?",
                detail: "An agent wants to share cursor-agent MCP OAuth sign-ins across project folders."
            )
        case "integrations.githubAlerts" where !current.integrations.githubAlerts && next.integrations.githubAlerts:
            return DesktopApproval(
                title: "Turn on GitHub alerts?",
                detail: "An agent wants to enable polling GitHub via gh for PR, CI, and review alerts."
            )
        case "telegram.enabled" where !current.telegram.enabled && next.telegram.enabled:
            return DesktopApproval(
                title: "Turn on Telegram bridge?",
                detail: "An agent wants to enable the Telegram bot bridge, which polls api.telegram.org."
            )
        case "remote.enabled" where !current.remote.enabled && next.remote.enabled:
            return DesktopApproval(
                title: "Turn on Remote API?",
                detail: "An agent wants to turn on the Remote API network listener for paired devices."
            )
        case "automations.autoApprove" where !current.automations.autoApprove && next.automations.autoApprove:
            return DesktopApproval(
                title: "Turn on automation auto-approve?",
                detail: "An agent wants to auto-approve agent-written commands, scripts, and prompts without asking."
            )
        case "screenCapture.excludedApps":
            let removed = Set(current.screenCapture.excludedApps).subtracting(next.screenCapture.excludedApps)
            guard !removed.isEmpty else { return nil }
            let list = removed.sorted().joined(separator: ", ")
            return DesktopApproval(
                title: "Remove app from Never capture?",
                detail: "An agent wants to stop excluding \(list) from screen capture."
            )
        case "desktopControl.taskLimit.enabled" where current.desktopControl.taskLimit.enabled && !next.desktopControl.taskLimit.enabled:
            return DesktopApproval(
                title: "Turn off desktop task money limit?",
                detail: "An agent wants to disable the per-task cost limit for the desktop helper."
            )
        case "desktopControl.taskLimit.dollars" where next.desktopControl.taskLimit.dollars > current.desktopControl.taskLimit.dollars:
            return DesktopApproval(
                title: "Raise desktop task money limit?",
                detail: "An agent wants to raise the desktop helper's per-task cost limit from \(DesktopTaskLimit.format(current.desktopControl.taskLimit.dollars)) to \(DesktopTaskLimit.format(next.desktopControl.taskLimit.dollars))."
            )
        case "desktopControl.saveFramesFolder":
            let old = current.desktopControl.saveFramesFolder.trimmingCharacters(in: .whitespacesAndNewlines)
            let updated = next.desktopControl.saveFramesFolder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !updated.isEmpty, updated != old else { return nil }
            return DesktopApproval(
                title: "Save desktop helper screenshots?",
                detail: "An agent wants to save desktop helper screenshots to \"\(updated)\"."
            )
        case "telegram.allowedUsers" where current.telegram.allowedUsers != next.telegram.allowedUsers:
            return DesktopApproval(
                title: "Change allowed Telegram users?",
                detail: "An agent wants to modify who can message your chat from Telegram."
            )
        case "voice.baseUrl" where current.voice.baseUrl != next.voice.baseUrl:
            return DesktopApproval(
                title: "Change voice server URL?",
                detail: "An agent wants to change voice.baseUrl to \"\(next.voice.baseUrl)\", which receives audio and your voice API key."
            )
        case "desktopControl.speech" where current.desktopControl.speech != next.desktopControl.speech:
            return DesktopApproval(
                title: "Change desktop speech configuration?",
                detail: "An agent wants to change the desktop agent's speech-to-text provider or server configuration."
            )
        case "chat.agentPrograms":
            let addedOrChanged = next.chat.agentPrograms.filter { current.chat.agentPrograms[$0.key] != $0.value }
            guard !addedOrChanged.isEmpty else { return nil }
            let summary = addedOrChanged.keys.sorted().joined(separator: ", ")
            return DesktopApproval(
                title: "Change agent executable path?",
                detail: "An agent wants to override the executable program for: \(summary)."
            )
        case "meetings.enabled" where !current.meetings.enabled && next.meetings.enabled:
            return DesktopApproval(
                title: "Turn on meeting transcripts?",
                detail: "An agent wants to enable meeting recording and transcription."
            )
        case "meetings.recogniseSpeakers" where !current.meetings.recogniseSpeakers && next.meetings.recogniseSpeakers:
            return DesktopApproval(
                title: "Turn on speaker recognition?",
                detail: "An agent wants to enable biometric speaker recognition in meetings."
            )
        case "memory.learnFromScreen" where !current.memory.learnFromScreen && next.memory.learnFromScreen:
            return DesktopApproval(
                title: "Learn memory from screen captures?",
                detail: "An agent wants to include screen capture text in memory digest passes."
            )
        case "tasks.inboxScanScreen" where !current.tasks.inboxScanScreen && next.tasks.inboxScanScreen:
            return DesktopApproval(
                title: "Scan screen captures for inbox items?",
                detail: "An agent wants to include screen capture text in periodic inbox scans."
            )
        case "integrations.trackAgents" where !current.integrations.trackAgents && next.integrations.trackAgents:
            return DesktopApproval(
                title: "Turn on coding-agent tracking?",
                detail: "An agent wants to enable status hooks in your coding agents' config files."
            )
        case "integrations.cursorHooks" where !current.integrations.cursorHooks && next.integrations.cursorHooks:
            return DesktopApproval(
                title: "Install Cursor hooks?",
                detail: "An agent wants to install ironpet status hooks in ~/.cursor/hooks.json."
            )
        case "integrations.claudeHooks" where !current.integrations.claudeHooks && next.integrations.claudeHooks:
            return DesktopApproval(
                title: "Install Claude Code hooks?",
                detail: "An agent wants to install ironpet status hooks in ~/.claude/settings.json."
            )
        case "integrations.hooks":
            let enabled = next.integrations.hooks.filter { $0.value && current.integrations.hooks[$0.key] != true }
            guard !enabled.isEmpty else { return nil }
            let agents = enabled.keys.sorted().joined(separator: ", ")
            return DesktopApproval(
                title: "Install agent hooks?",
                detail: "An agent wants to install ironpet status hooks for: \(agents)."
            )
        default:
            return nil
        }
    }

    // MARK: - Helpers

    private static func inferredType(of value: Any, fallback: Any) -> String {
        let sample = value is NSNull ? fallback : value
        if sample is NSNull { return "string" }
        if isJSONBool(sample) { return "boolean" }
        if let num = numericValue(sample) {
            return num.rounded() == num && !isFloatingNumber(sample) ? "integer" : "number"
        }
        if sample is String { return "string" }
        if sample is [Any] { return "array" }
        if sample is [String: Any] { return "object" }
        return "string"
    }

    private static func isJSONBool(_ value: Any) -> Bool {
        #if canImport(Darwin)
        guard let num = value as? NSNumber else { return false }
        return CFGetTypeID(num) == CFBooleanGetTypeID()
        #else
        return value is Bool
        #endif
    }

    private static func isFloatingNumber(_ value: Any) -> Bool {
        guard let num = value as? NSNumber, !isJSONBool(value) else { return false }
        let objCType = String(cString: num.objCType)
        return objCType == "d" || objCType == "f"
    }

    private static func numericValue(_ value: Any) -> Double? {
        if isJSONBool(value) { return nil }
        if let n = value as? NSNumber { return n.doubleValue }
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        return nil
    }

    private static func formatNumber(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    private static func setLeaf(parts: ArraySlice<String>, value: Any, in base: [String: Any], defaults: [String: Any]) -> [String: Any] {
        guard let head = parts.first else { return base }
        var result = base
        let tail = parts.dropFirst()
        if tail.isEmpty {
            if value is NSNull {
                result[head] = defaults[head]
            } else {
                result[head] = value
            }
        } else {
            let child = base[head] as? [String: Any] ?? [:]
            let childDefaults = defaults[head] as? [String: Any] ?? [:]
            result[head] = setLeaf(parts: tail, value: value, in: child, defaults: childDefaults)
        }
        return result
    }
}
