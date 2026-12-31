import Foundation
import IronPetKit

/// The host routes only the desktop app uses: the journal, the prompts, the writing rules, the path of `automations.json` and the
/// settings the Mac's own Settings pages edit. A phone cannot call the writes (`403 desktop_only`). The desktop app may call them when it
/// runs on the same computer as the host, or on another computer that holds Full control (`RemoteScope.desktop`), which a desktop app
/// that pairs with a code holds from the start. The few routes that only work on the server's computer answer `403 server_computer_only`. `docs/protocol.md` lists every route with its decision.
/// Reads of the journal, prompts and writing rules follow the device token like every other route.
@MainActor
package struct RemoteDesktopHost {
    /// `desktop` is the answer of `isLocalDesktop(_:local:)` for the calling device and connection. `sameMachine` is the answer of
    /// `isSameMachineDesktop(_:local:)`, which the routes that stay on the server's computer check.
    package init(api: IronPetAPI, desktop: Bool, sameMachine: Bool) {
        self.api = api
        self.desktop = desktop
        self.sameMachine = sameMachine
    }

    package let api: IronPetAPI
    /// Whether the caller is a desktop app that may write: the one on this computer, or one that holds Full control. Only that caller may write.
    package let desktop: Bool
    /// Whether the caller is the desktop app on the server's own computer. The routes that give access to the server need this.
    package let sameMachine: Bool

    /// Today's rule for the desktop app on the server's own computer. A device kind is what the client says of itself at pairing, so the
    /// kind alone proves nothing. All three must hold:
    /// 1. the device is of kind `windows`;
    /// 2. it paired through the loopback listener with no forwarded origin (`RemoteDevice.localPairing`), so it was on this machine;
    /// 3. this request also came in on the loopback listener with no forwarded origin (`local`), so it is on this machine now.
    /// A local tunnel to the loopback listener (`ssh -L`) passes all three. The routes that give access to the server and the routes
    /// that start a sign-in on the server's browser need this rule (`serverComputerOnly`).
    package nonisolated static func isSameMachineDesktop(_ device: RemoteDevice?, local: Bool) -> Bool {
        guard let device else { return false }
        return RemoteChat.mayApproveRuntime(kind: device.kind.rawValue) && device.localPairing && local
    }

    /// Who may use the voice agent and where it acts. The rule rests on the server's own records, never on what the client says.
    package enum VoiceAgentAccess: Equatable {
        /// The desktop app on the server's own computer: the agent acts on this computer through the server's own adapters.
        case sameMachine
        /// The desktop app on another computer: the agent acts on that computer through its tool channel.
        case remote
        /// A phone, a watch, a Mac, a desktop app without Full control, or one with no open tool channel.
        case refused
        /// The desktop app on the server's own computer, on a server that has no adapters of its own (Windows or Linux): the agent acts through
        /// the app's tool channel, as for another computer, and this answer says the channel is not open. It never passes.
        case sameMachineNoChannel
    }

    /// The voice agent's gate. The desktop app on the server's own computer passes (`isSameMachineDesktop`). A desktop app on another
    /// computer passes only with all three: device kind `windows` (the desktop app's kind), Full control (`RemoteScope.desktop`, set by
    /// the user on the server's computer) and an open device tool channel from that device (`channelOpen`, read from the server's own
    /// channel table). The client's own Desktop control switch is checked by the client, which refuses every call when it is off.
    ///
    /// `hostActsThroughDevice` is true on a server with no adapters of its own, which is the Windows or Linux server: the desktop app on its own
    /// computer then passes as `remote` with its tool channel, and is refused as `sameMachineNoChannel` while the channel is not open.
    /// A phone, or any device that is not the same-machine desktop app, gets what it got before.
    package nonisolated static func voiceAgentAccess(_ device: RemoteDevice?, local: Bool, channelOpen: Bool, hostActsThroughDevice: Bool = false) -> VoiceAgentAccess {
        guard let device else { return .refused }
        if isSameMachineDesktop(device, local: local) {
            if !hostActsThroughDevice { return .sameMachine }
            return channelOpen ? .remote : .sameMachineNoChannel
        }
        if device.kind == .windows, device.has(RemoteScope.desktop), channelOpen { return .remote }
        return .refused
    }

    package nonisolated static func mayUseVoiceAgent(_ device: RemoteDevice?, local: Bool, channelOpen: Bool, hostActsThroughDevice: Bool = false) -> Bool {
        switch voiceAgentAccess(device, local: local, channelOpen: channelOpen, hostActsThroughDevice: hostActsThroughDevice) {
        case .sameMachine, .remote: return true
        case .refused, .sameMachineNoChannel: return false
        }
    }

    /// What a same-machine desktop app reads when its tool channel is not open on a server that acts through it.
    package static let channelClosedText = "Turn on Desktop control in the desktop app first."

    /// The one rule for every desktop-only route, including the runtime download of `POST /v1/chat/runtime`: the desktop app on the same
    /// computer (`isSameMachineDesktop`), or a device of kind `windows` that holds Full control. Nothing the client sends sets the
    /// scope: only the user, on the server's computer. The caller reads the device from the store on every request, so taking the grant
    /// back refuses the next call. A phone, a watch or a Mac never passes, even with the scope written into the store by hand.
    package nonisolated static func isLocalDesktop(_ device: RemoteDevice?, local: Bool) -> Bool {
        guard let device else { return false }
        return isSameMachineDesktop(device, local: local) || (device.kind == .windows && device.has(RemoteScope.desktop))
    }

    /// What the caller of the current request is called in `desktopOnly()`'s message. The gate sets it for the request.
    package struct Caller: Sendable {
        package init(device: String, server: String) {
            self.device = device
            self.server = server
        }

        package let device: String
        package let server: String
    }

    @TaskLocal package static var caller: Caller?

    package static func desktopOnly() -> RemoteFailure {
        let name = caller?.device ?? "this device", server = caller?.server ?? "the computer that runs ironpet"
        return RemoteFailure(status: 403, code: "desktop_only",
                             message: "Turn on Full control for \(name) in ironpet Settings → Devices on \(server) to do this from another computer.")
    }

    /// A route that stays on the server's own computer, even for a device that holds Full control. `reason` says why.
    package static func serverComputerOnly(reason: String) -> RemoteFailure {
        RemoteFailure(status: 403, code: "server_computer_only", message: "This can only be done on the computer that runs ironpet: \(reason)")
    }

    /// Throws `serverComputerOnly` unless the caller is the desktop app on the server's own computer.
    package func requireSameMachine(_ reason: String) throws {
        guard sameMachine else {
            if desktop { throw Self.serverComputerOnly(reason: reason) }
            throw Self.desktopOnly()
        }
    }

    package func requireDesktop() throws {
        guard desktop else { throw Self.desktopOnly() }
    }

    private static func iso(_ date: Date) -> String { ISO8601Formats.string(from: date) }

    // MARK: Journal

    private static func entry(_ e: JournalEntry, withBody: Bool) -> [String: Any] {
        var object: [String: Any] = [
            "day": e.day, "finalized": e.finalized, "updated": iso(e.updated), "screen_recorded": e.screenRecorded,
            "top_apps": e.topApps.map { ["bundle_id": $0.bundleId, "name": $0.name] },
            "times": e.times.map { ["name": $0.name, "minutes": $0.minutes, "label": $0.label] },
        ]
        if withBody {
            object["body"] = e.body
        } else {
            let bullets = Self.bullets(e.body)
            object["preview"] = Array(bullets.prefix(Self.previewLines))
            object["more"] = max(0, bullets.count - Self.previewLines)
        }
        return object
    }

    /// How many bullets of an entry the list shows, as the Mac's Timeline cards do.
    static let previewLines = 3

    /// The bullet lines of an entry's Markdown, without the dash.
    static func bullets(_ body: String) -> [String] {
        body.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") else { return nil }
            return String(trimmed.dropFirst(2))
        }
    }

    /// `GET /v1/journal/days`: every day that has an entry, newest first, without the text. `enabled` is the journal setting.
    package func journalDays() -> [String: Any] {
        guard let journal = api.journal else { return ["enabled": false, "days": [[String: Any]]()] }
        return ["enabled": journal.enabled, "days": journal.days().map { Self.entry($0, withBody: false) }]
    }

    /// `GET /v1/journal/:day`: one entry with its text. The day is `yyyy-MM-dd`.
    package func journalDay(_ day: String) throws -> [String: Any] {
        guard JournalDay.start(day) != nil else { throw RemoteFailure.invalid("a day is written yyyy-MM-dd") }
        guard let entry = api.journal?.entry(day: day) else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no journal entry for \(day)")
        }
        return Self.entry(entry, withBody: true)
    }

    /// `GET /v1/journal/apps/icon?id=<bundle id>`: the PNG of an app the journal names, for the Timeline's badges. Only the apps of journal
    /// entries are served, so the route does not list the machine's apps. 404 when the host has no icon for it.
    package func journalAppIcon(_ id: String) throws -> Data {
        guard let journal = api.journal, journal.days().contains(where: { $0.topApps.contains { $0.bundleId == id } }),
              let png = api.appIcons?(id) else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no icon for \(id)")
        }
        return png
    }

    /// `POST /v1/journal/:day/regenerate`: writes the day's entry again now, as the Mac's "Write again" does. Desktop only, because it spends
    /// the host's agent quota. Answers `{outcome}`, one of `written`, `unchanged`, `empty`, `skipped` and `failed`, with a `message` for the last two.
    package func regenerateJournalDay(_ day: String) async throws -> [String: Any] {
        try requireDesktop()
        guard JournalDay.start(day) != nil else { throw RemoteFailure.invalid("a day is written yyyy-MM-dd") }
        guard let journal = api.journal else { throw Self.unavailable("the journal") }
        switch await journal.regenerate(day: day) {
        case .written: return ["outcome": "written"]
        case .unchanged: return ["outcome": "unchanged"]
        case .empty: return ["outcome": "empty"]
        case .skipped(let why): return ["outcome": "skipped", "message": why]
        case .failed(let why): return ["outcome": "failed", "message": why]
        }
    }

    // MARK: Prompts

    private static func prompt(_ p: PromptsAPI.Prompt) -> [String: Any] {
        var object: [String: Any] = [
            "id": p.id, "title": p.title, "placeholders": p.placeholders, "required": p.required, "text": p.text,
            "default_text": p.defaultText, "state": p.state == .standard ? "standard" : (p.state == .edited ? "edited" : "updated"),
        ]
        if let update = p.update { object["update"] = ["previous": update.previous, "current": update.current] }
        return object
    }

    /// `GET /v1/prompts`.
    package func prompts() -> [String: Any] { ["prompts": api.prompts.list().map(Self.prompt)] }

    /// `GET /v1/prompts/:id`.
    package func prompt(_ id: String) throws -> [String: Any] { Self.prompt(try failing { try api.prompts.get(id) }) }

    /// `PUT /v1/prompts/:id` with `{text}`, or `POST /v1/prompts/:id/reset`, or `POST /v1/prompts/:id/keep`.
    package func savePrompt(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let text = body["text"] as? String else { throw RemoteFailure.invalid("text is required") }
        return Self.prompt(try failing { try api.prompts.save(id, text: text) })
    }

    package func resetPrompt(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        return Self.prompt(try failing { try api.prompts.reset(id) })
    }

    package func keepPrompt(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        return Self.prompt(try failing { try api.prompts.keepMine(id) })
    }

    // MARK: First run

    func onboardingHost() throws -> any OnboardingHostControl {
        guard let host = api.onboardingHost else { throw Self.unavailable("The first-run setup") }
        return host
    }

    /// `GET /v1/onboarding/agent-models?agent=<id>`: the models the agent offers, read without a chat. `{models: [{id, name}], available}`;
    /// `available` is false, with no models, when the agent cannot start, needs a sign-in or lists none. An entry the agent calls its
    /// default is left out, because the picker has one Default that saves no model. Desktop only.
    package func onboardingAgentModels(agent id: String) async throws -> [String: Any] {
        try requireDesktop()
        let host = try onboardingHost()
        guard !id.isEmpty else { throw RemoteFailure.invalid("agent is required") }
        let models = (await host.models(agent: id) ?? []).filter { $0.id.lowercased() != "default" }
        return ["models": models.map { ["id": $0.id, "name": $0.name] }, "available": !models.isEmpty]
    }

    func builtinState(_ host: any OnboardingHostControl) -> [String: Any] {
        var object: [String: Any] = [
            "provider": host.builtinProvider.rawValue,
            "providers": BuiltinAgentProvider.allCases.map { ["id": $0.rawValue, "name": $0.displayName, "key_set": host.builtinKeySet($0)] as [String: Any] },
        ]
        switch host.builtinState {
        case .notInstalled: object["state"] = "not_installed"
        case .installing(let progress):
            object["state"] = "installing"
            object["phase"] = progress.phase
            object["detail"] = progress.detail
            if let fraction = progress.fraction { object["fraction"] = fraction }
        case .ready(let version): object["state"] = "ready"; object["version"] = version
        case .failed(let message): object["state"] = "failed"; object["message"] = message
        }
        return object
    }

    /// `GET /v1/onboarding/builtin-agent`: `{state: not_installed|installing|ready|failed, phase?, detail?, fraction?, version?, message?,
    /// provider, providers: [{id, name, key_set}]}`. The key is never in the answer. Desktop only.
    package func builtinAgentState() throws -> [String: Any] {
        try requireDesktop()
        return builtinState(try onboardingHost())
    }

    /// `POST /v1/onboarding/builtin-agent/install`: starts the download of the Pi release, checked against the release's published
    /// SHA-256 sums as the Mac does, and answers the state at once. Desktop only.
    package func builtinAgentInstall() throws -> [String: Any] {
        try requireDesktop()
        let host = try onboardingHost()
        host.installBuiltin()
        return builtinState(host)
    }

    /// `PUT /v1/onboarding/builtin-agent/key` with `{provider, key}`: stores the key in the secret store, makes the provider the built-in
    /// agent's, and answers the state. A blank key removes the saved one. Desktop only.
    package func builtinAgentSaveKey(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let host = try onboardingHost()
        guard let raw = body["provider"] as? String, let provider = BuiltinAgentProvider(rawValue: raw) else {
            throw RemoteFailure.invalid("provider must be anthropic, openai or openrouter")
        }
        guard let key = body["key"] as? String else {
            host.setBuiltinProvider(provider)
            return builtinState(host)
        }
        guard key.count <= 512 else { throw RemoteFailure.invalid("The key can have up to 512 characters.") }
        guard host.saveBuiltinKey(key.trimmingCharacters(in: .whitespacesAndNewlines), provider: provider) else {
            throw RemoteFailure(status: 500, code: "secret_store", message: "the host's secret store did not take the key")
        }
        return builtinState(host)
    }

    private func petState(_ host: any OnboardingHostControl) -> [String: Any] {
        switch host.petState {
        case .idle: return ["state": "idle"]
        case .creating(let description): return ["state": "creating", "description": description]
        case .ready(let description, let name): return ["state": "ready", "description": description, "name": name]
        case .failed(let description, let reason): return ["state": "failed", "description": description, "reason": reason]
        }
    }

    /// `GET /v1/onboarding/pet`: how the pet the person asked for is coming along: `{state: idle|creating|ready|failed, description?, name?,
    /// reason?}`. `ready` means the new pet is already the host's pet. Desktop only.
    package func onboardingPetState() throws -> [String: Any] {
        try requireDesktop()
        return petState(try onboardingHost())
    }

    /// `POST /v1/onboarding/pet` with `{description}`: draws a pet from the sentence as a background job on the chat's agent, as the Mac's
    /// "Create your own" does, and answers the state at once (`400` for a blank description). The pet the person has stays until the
    /// new sheet is in use. Desktop only.
    package func onboardingPetStart(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let host = try onboardingHost()
        guard let text = body["description"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RemoteFailure.invalid("description is required")
        }
        host.startPet(description: text)
        return petState(host)
    }

    // MARK: Writing style

    private static func rule(_ r: WritingRule) -> [String: Any] {
        var object: [String: Any] = [
            "id": r.id, "text": r.text, "scope": r.scope.description, "source": r.source.rawValue, "enabled": r.enabled,
            "edited": r.edited, "created": iso(r.created), "updated": iso(r.updated),
        ]
        if let name = r.scopeName { object["scope_name"] = name }
        return object
    }

    /// `GET /v1/writing-style`.
    package func writingRules() -> [String: Any] { ["rules": api.writingStyle.list().map(Self.rule)] }

    /// `GET /v1/writing-style/drafts`: the latest runs of the reply shortcut, newest first, as Settings, Writing style lists them.
    /// `{drafts: [{id, app, app_name, title, time, prompt, answer?, draft?, outcome, detail?}], limit}`. `outcome` is `written`, `no_reply` or
    /// `error`. Empty with screen capture off, and on a host that stores no captures.
    package func writingDrafts() throws -> [String: Any] {
        try requireDesktop()
        let drafts = api.writingStyle.recentDrafts().map { run -> [String: Any] in
            var row: [String: Any] = ["id": run.id, "app": run.app, "app_name": run.appName, "title": run.title, "time": Self.iso(run.at),
                                      "prompt": run.prompt, "outcome": run.outcome.rawValue]
            if let answer = run.answer { row["answer"] = answer }
            if let draft = run.draft { row["draft"] = draft }
            if let detail = run.detail { row["detail"] = detail }
            return row
        }
        return ["drafts": drafts, "limit": WritingStyleAPI.recentDraftLimit]
    }

    /// `GET /v1/screen/apps`: the apps screen capture has stored text of, most captured first, for the Add app menu of Never capture.
    /// `{apps: [{id, name, captures}]}`.
    package func screenApps() throws -> [String: Any] {
        try requireDesktop()
        guard let screen = api.screen else { throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "screen capture is not available on this host") }
        return ["apps": screen.seenApps().map { ["id": $0.bundleId, "name": $0.name, "captures": $0.captures] as [String: Any] }]
    }

    /// `POST /v1/writing-style` with `{text, scope?, scope_name?}`. The scope is `all`, `app:<bundle id>` or `site:<host>`.
    package func addWritingRule(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let text = body["text"] as? String else { throw RemoteFailure.invalid("text is required") }
        let scopeText = body["scope"] as? String ?? "all"
        guard let scope = WritingRuleScope(stored: scopeText) else { throw RemoteFailure.invalid("scope must be all, app:<bundle id> or site:<host>") }
        let request = AddWritingRuleRequest(text: text, scope: scope, scopeName: body["scope_name"] as? String, source: .user)
        return Self.rule(try failing { try api.writingStyle.add(request) })
    }

    /// `PATCH /v1/writing-style/:id` with `{text?}` and `{enabled?}`.
    package func patchWritingRule(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard body["text"] != nil || body["enabled"] != nil else { throw RemoteFailure.invalid("send text or enabled") }
        var rule: WritingRule?
        if let text = body["text"] {
            guard let text = text as? String else { throw RemoteFailure.invalid("text must be a string") }
            rule = try failing { try api.writingStyle.edit(id, text: text) }
        }
        if let enabled = body["enabled"] {
            guard let enabled = enabled as? Bool else { throw RemoteFailure.invalid("enabled must be true or false") }
            rule = try failing { try api.writingStyle.setEnabled(id, enabled) }
        }
        return Self.rule(try rule ?? failing { try api.writingStyle.get(id) })
    }

    /// `DELETE /v1/writing-style/:id`.
    package func deleteWritingRule(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        try failing { try api.writingStyle.delete(id) }
        return ["deleted": id]
    }

    // MARK: automations.json

    /// `GET /v1/automations/file`: the absolute path of `automations.json`, for the desktop app that opens it.
    package func automationsFile(paths: AutomationPaths = .standard) throws -> [String: Any] {
        try requireDesktop()
        return ["path": paths.file.path, "exists": FileManager.default.fileExists(atPath: paths.file.path)]
    }

    /// `DELETE /v1/automations/logs`, or with `?id=` one automation's lines only: the log page's Clear. The lines are the host's own, so
    /// only the desktop app deletes them.
    package func clearAutomationLogs(id: String?) throws -> [String: Any] {
        try requireDesktop()
        api.automations.clearLogs(automation: id)
        return ["cleared": true]
    }

    // MARK: Settings

    /// `GET /v1/settings/file`: the absolute path of `config.json`, for the desktop app that opens it. The file is written first when the
    /// host has not saved one yet, as the Mac's Open config.json button does.
    package func settingsFile() throws -> [String: Any] {
        try requireDesktop()
        if !FileManager.default.fileExists(atPath: Config.file.path) { try? api.settings.config.save() }
        return ["path": Config.file.path, "exists": FileManager.default.fileExists(atPath: Config.file.path)]
    }

    /// What a setting's value must be.
    package enum Rule {
        case bool
        case int(ClosedRange<Int>)
        case double(ClosedRange<Double>)
        case text(max: Int)
        /// A string or null, which clears it.
        case optionalText(max: Int)
        /// A string that may be empty, never null.
        case freeText(max: Int)
        case choice([String])
        case url
        case textList(max: Int)
        /// `HH:mm`, 24 hours.
        case clock
        /// Day names from `mon` to `sun`, each once.
        case days
    }

    /// The keys the Mac's Settings pages and onboarding steps edit, with what each value may be. The ranges are the Mac's own.
    package static let desktopKeys: [String: Rule] = [
        "memory.digestMinutes": .int(Config.Memory.digestMinutesRange),
        "memory.learnFromMeetings": .bool, "memory.learnFromScreen": .bool, "memory.reflect": .bool,
        "memory.reflectAgent": .optionalText(max: 64), "memory.reflectModel": .optionalText(max: 128),
        "tasks.inboxScan": .bool, "tasks.inboxScanMinutes": .int(Config.Tasks.inboxScanMinutesRange),
        "tasks.inboxScanScreen": .bool, "tasks.inboxScanBubbles": .bool, "tasks.inboxReview": .bool,
        "tasks.inboxReviewMinutes": .int(Config.Tasks.inboxReviewMinutesRange), "tasks.meetingSuggestions": .bool,
        "tasks.meetingSuggestionBubbles": .bool, "meetings.ignoredMicApps": .textList(max: 200),
        "screenCapture.enabled": .bool, "screenCapture.ocr": .bool, "screenCapture.retentionDays": .int(1...365),
        "screenCapture.excludedApps": .textList(max: 200),
        "desktopControl.enabled": .bool, "journal.enabled": .bool, "journal.retentionDays": .int(Config.Journal.retentionDaysRange),
        "meetings.enabled": .bool, "meetings.autoSummary": .bool, "meetings.offerToRecordCalls": .bool,
        "meetings.suggestRoomRecordings": .bool, "meetings.recogniseSpeakers": .bool, "meetings.summaryAgent": .text(max: 64),
        "meetings.summaryModel": .optionalText(max: 128),
        "meetings.transcriptCharacters": .int(Config.Meetings.transcriptCharactersRange),
        "voice.enabled": .bool, "voice.baseUrl": .url, "voice.model": .text(max: 200), "voice.holdToTalk": .bool,
        "voice.provider": .choice(["server", "onDevice"]),
        "voiceMode.silenceSeconds": .int(Config.VoiceMode.silenceRange), "voiceMode.endPauseSeconds": .double(Config.VoiceMode.endPauseRange),
        "voiceMode.speakJobUpdates": .bool,
        "review.enabled": .bool, "review.weekday": .int(1...7), "review.hour": .int(0...23), "review.minute": .int(0...59),
        "nudges.mode": .choice(["quiet", "proactive"]), "nudges.workHours.enabled": .bool, "nudges.workHours.start": .clock,
        "nudges.workHours.end": .clock, "nudges.workHours.weekdays": .days,
        "speech.enabled": .bool, "speech.voice": .text(max: 64), "speech.model": .text(max: 200),
        "speech.speed": .double(Config.Speech.speedRange), "voice.removeFillerWords": .bool,
        "chat.pasteAttachmentChars": .int(Config.Chat.pasteCharsRange), "chat.pasteAttachmentLines": .int(Config.Chat.pasteLinesRange),
        "automations.autoApprove": .bool, "automations.autoApproveBubbles": .bool, "automations.autoFix": .bool,
        "automations.logRetentionDays": .int(1...365),
        "remote.machineName": .optionalText(max: 80), "integrations.shareMCPSignIns": .bool, "telegram.enabled": .bool,
        // Whisper Small is for a Windows or Linux server. `checkDesktopPatch` accepts it only from a host whose models control lists it.
        "voice.transcriptionModel": .choice(SpeechModelID.allCases.filter { $0 != .whisperSmall }.map(\.rawValue)),
        "chat.builtinOpenAIAuth": .choice(["apiKey", "chatgpt"]),
        "replyDraft.agent": .optionalText(max: 64), "replyDraft.model": .optionalText(max: 128), "replyDraft.myNames": .textList(max: 50),
    ].merging(desktopAgentKeys) { a, _ in a }

    /// Settings, Desktop agent: the keys the desktop app's page writes, with the Mac's ranges. An empty model name or folder is allowed
    /// (the provider's default, and off), so these are `.freeText`, not `.text`. The two word lists are lists of texts, at most
    /// `DesktopInterruptWords.maxEntries` each, and the host cleans them the way the Mac's field does.
    private static let desktopAgentKeys: [String: Rule] = [
        "desktopControl.agentProvider": .choice(DesktopAgentProvider.allCases.map(\.rawValue)),
        "desktopControl.agentModel": .freeText(max: 128),
        "desktopControl.companion": .choice(Config.DesktopCompanion.allCases.map(\.rawValue)),
        "desktopControl.elementList": .bool, "desktopControl.showStatusLabel": .bool, "desktopControl.showTaskTime": .bool,
        "desktopControl.agentEffort": .choice(DesktopEffortLevel.allCases.map(\.rawValue)),
        "desktopControl.agentEffortMax": .choice(DesktopEffortLevel.allCases.map(\.rawValue)),
        "desktopControl.taskLimit.enabled": .bool,
        "desktopControl.taskLimit.dollars": .double(0.01...DesktopTaskLimit.maxDollars),
        "desktopControl.agentEndPauseSeconds": .double(Config.DesktopControl.agentEndPauseRange),
        "desktopControl.saveFramesFolder": .freeText(max: 1024),
        "desktopControl.stopWords": .textList(max: DesktopInterruptWords.maxEntries),
        "desktopControl.waitWords": .textList(max: DesktopInterruptWords.maxEntries),
        "desktopControl.speakReplies": .bool, "desktopControl.wakeWord": .bool,
        "desktopControl.speech.provider": .choice(VoiceProvider.allCases.map(\.rawValue)),
        "desktopControl.speech.baseUrl": .freeText(max: 500), "desktopControl.speech.model": .freeText(max: 128),
    ]

    private static func check(_ value: Any, _ rule: Rule, key: String) throws {
        func bad(_ what: String) -> RemoteFailure { RemoteFailure.invalid("\"\(key)\" must be \(what)") }
        switch rule {
        case .bool:
            guard let n = value as? NSNumber, n.isJSONBoolean else { throw bad("true or false") }
        case .int(let range):
            guard let n = value as? NSNumber, !n.isJSONBoolean, n.doubleValue == n.doubleValue.rounded(),
                  n.doubleValue >= Double(range.lowerBound), n.doubleValue <= Double(range.upperBound) else {
                throw bad("a whole number from \(range.lowerBound) to \(range.upperBound)")
            }
        case .double(let range):
            guard let n = value as? NSNumber, !n.isJSONBoolean, range.contains(n.doubleValue) else {
                throw bad("a number from \(range.lowerBound) to \(range.upperBound)")
            }
        case .text(let max):
            guard let s = value as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty, s.count <= max else { throw bad("text of 1 to \(max) characters") }
        case .optionalText(let max):
            guard value is NSNull || ((value as? String).map { $0.count <= max } ?? false) else { throw bad("text of up to \(max) characters, or null") }
        case .freeText(let max):
            guard let s = value as? String, s.count <= max else { throw bad("text of up to \(max) characters") }
        case .choice(let options):
            guard let s = value as? String, options.contains(s) else { throw bad("one of " + options.joined(separator: ", ")) }
        case .url:
            guard let s = value as? String, let url = URL(string: s), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
                  s.count <= 500 else { throw bad("an http or https address") }
        case .clock:
            guard let s = value as? String, Config.Nudges.WorkHours.minutes(s) != nil else { throw bad("a time written HH:mm") }
        case .days:
            guard let list = value as? [String], !list.isEmpty, Set(list).count == list.count,
                  list.allSatisfy({ Config.Nudges.WorkHours.dayNames.contains($0) }) else { throw bad("day names from mon to sun, each once") }
        case .textList(let max):
            guard let list = value as? [Any], list.count <= max, list.allSatisfy({ ($0 as? String).map { !$0.isEmpty && $0.count <= 200 } ?? false }) else {
                throw bad("a list of up to \(max) texts")
            }
        }
    }

    /// `PATCH /v1/settings` from the desktop app. Every key is checked against `desktopKeys` and every value against its rule before
    /// anything is written, so a bad key or value changes nothing. The caller handles the keys of a phone first.
    package func checkDesktopPatch(_ patch: [String: Any]) throws {
        try requireDesktop()
        for (path, value) in RemotePhoneSettings.leaves(patch) {
            if RemotePhoneSettings.allowed.contains(path) {
                // The phone's own check keeps a sprite to the gallery, and the desktop has `POST /v1/settings/pet` for that.
                if path == "pet.sprite", !(value is NSNull) { throw RemoteFailure.forbidden("\"pet.sprite\" can only be a pet of the gallery; pick one with POST /v1/settings/pet") }
                continue
            }
            guard let rule = Self.desktopKeys[path] else { throw RemoteFailure.forbidden("\"\(path)\" cannot be changed from the desktop app") }
            if path == "voice.transcriptionModel", value as? String == SpeechModelID.whisperSmall.rawValue, api.speechModels?.catalog == .windowsLinux { continue }
            try Self.check(value, rule, key: path)
        }
    }

    /// The settings the desktop pages show: the phone's object plus these sections. A secret is never here; `*_key_set` says whether one is.
    package func settingsSections(voiceKeySet: Bool) -> [String: Any] {
        let c = api.settings.config
        // Spelled out: a nil inside `a ?? NSNull()` over an optional chain can reach Any as a nested optional, which JSON cannot write.
        let lastError: Any
        if let reason = api.memory?.lastPassError() { lastError = reason } else { lastError = NSNull() }
        return [
            "memory": ["digestMinutes": c.memory.digestMinutes, "learnFromMeetings": c.memory.learnFromMeetings,
                       "learnFromScreen": c.memory.learnFromScreen, "reflect": c.memory.reflect,
                       "reflectAgent": c.memory.reflectAgent ?? NSNull(), "reflectModel": c.memory.reflectModel ?? NSNull(),
                       "lastError": lastError],
            "tasks": ["inboxScan": c.tasks.inboxScan, "inboxScanMinutes": c.tasks.inboxScanMinutes, "inboxScanScreen": c.tasks.inboxScanScreen,
                      "inboxScanBubbles": c.tasks.inboxScanBubbles, "inboxReview": c.tasks.inboxReview,
                      "inboxReviewMinutes": c.tasks.inboxReviewMinutes, "meetingSuggestions": c.tasks.meetingSuggestions,
                      "meetingSuggestionBubbles": c.tasks.meetingSuggestionBubbles],
            "screenCapture": ["enabled": c.screenCapture.enabled, "ocr": c.screenCapture.ocr, "retentionDays": c.screenCapture.retentionDays,
                              "excludedApps": c.screenCapture.excludedApps],
            "desktopControl": desktopControlSection(c.desktopControl),
            "journal": ["enabled": c.journal.enabled, "retentionDays": c.journal.retentionDays],
            "meetings": ["enabled": c.meetings.enabled, "autoSummary": c.meetings.autoSummary, "offerToRecordCalls": c.meetings.offerToRecordCalls,
                         "suggestRoomRecordings": c.meetings.suggestRoomRecordings, "recogniseSpeakers": c.meetings.recogniseSpeakers,
                         "summaryAgent": c.meetings.summaryAgent, "summaryModel": c.meetings.summaryModel ?? NSNull(),
                         "transcriptCharacters": c.meetings.transcriptCharacters, "ignoredMicApps": c.meetings.ignoredMicApps],
            "host": capabilities(),
            "nudges": ["mode": c.nudges.mode.rawValue,
                       "workHours": ["enabled": c.nudges.workHours.enabled, "start": c.nudges.workHours.start, "end": c.nudges.workHours.end,
                                     "weekdays": c.nudges.workHours.weekdays]],
            "voice": ["enabled": c.voice.enabled, "baseUrl": c.voice.baseUrl, "model": c.voice.model, "holdToTalk": c.voice.holdToTalk,
                      "provider": c.voice.provider.rawValue, "key_set": voiceKeySet, "removeFillerWords": c.voice.removeFillerWords,
                      "transcriptionModel": c.voice.transcriptionModel.rawValue],
            "review": ["enabled": c.review.enabled, "weekday": c.review.weekday, "hour": c.review.hour, "minute": c.review.minute,
                       "projectRules": c.review.projectRules.map { ["pattern": $0.pattern, "project": $0.project] }],
            "voiceMode": ["silenceSeconds": c.voiceMode.silenceSeconds, "endPauseSeconds": c.voiceMode.endPauseSeconds,
                          "speakJobUpdates": c.voiceMode.speakJobUpdates, "wakeWord": c.voiceMode.wakeWord],
            "speech": ["model": c.speech.model, "voice": c.speech.voice, "speed": c.speech.speed],
            // The shortcuts the user changed, by id. The desktop app reads the keys that end a spoken conversation and a reply draft.
            "shortcuts": c.shortcuts,
            "chat": ["pasteAttachmentChars": c.chat.pasteAttachmentChars, "pasteAttachmentLines": c.chat.pasteAttachmentLines],
            "remote": ["machineName": c.remote.machineName],
            "replyDraft": ["agent": c.replyDraft.agent as Any? ?? NSNull(), "model": c.replyDraft.model as Any? ?? NSNull(),
                           "myNames": c.replyDraft.myNames] as [String: Any],
            "integrations": ["shareMCPSignIns": c.integrations.shareMCPSignIns],
            "telegram": ["enabled": c.telegram.enabled],
            "automations": ["autoApprove": c.automations.autoApprove, "autoApproveBubbles": c.automations.autoApproveBubbles,
                            "autoFix": c.automations.autoFix, "logRetentionDays": c.automations.logRetentionDays],
        ]
    }

    // MARK: Voice: voices, preview and the word list

    /// `GET /v1/settings/voices`: the voice names the speech server offers for the saved speech model, each with the label the Mac shows.
    /// Empty when the server has no list or voice is not reachable.
    package func voiceVoices() async throws -> [String: Any] {
        try requireDesktop()
        let names = await api.voice.voices()
        return ["voices": names.map { ["id": $0, "label": Synthesizer.label(for: $0)] }]
    }

    /// `POST /v1/settings/voice-preview`: one line spoken with the saved voice, speed and speech model. The audio comes back as WAV chunks in
    /// base64 for the desktop app to play, and nothing plays on the host. A server that cannot speak answers `ok: false` with its message.
    package func voicePreview() async throws -> [String: Any] {
        try requireDesktop()
        let line = "Hi, I'm \(api.settings.config.pet.name). This is how I'll read your replies."
        do {
            var chunks: [String] = []
            for try await chunk in try api.voice.audio(SpeakRequest(text: line)) { chunks.append(chunk.audio.base64EncodedString()) }
            return ["ok": true, "message": "The server spoke the preview.", "chunks": chunks]
        } catch {
            return ["ok": false, "message": (error as? APIError)?.message ?? error.localizedDescription, "chunks": [String]()]
        }
    }

    private static func word(_ term: WordTerm) -> [String: Any] { ["id": term.id, "term": term.term, "misheard": term.misheard] }

    private static func cleanedForms(_ value: Any?) throws -> [String] {
        guard let list = value as? [String], list.count <= 20, list.allSatisfy({ $0.count <= 100 }) else {
            throw RemoteFailure.invalid("misheard must be a list of up to 20 texts")
        }
        return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func termText(_ value: Any?) throws -> String {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 100 else {
            throw RemoteFailure.invalid("term must be text of 1 to 100 characters")
        }
        return text
    }

    /// `GET /v1/voice/words`: the word list, each entry with its `id` (the term in lower case).
    package func wordList() throws -> [String: Any] {
        try requireDesktop()
        return ["words": VoiceVocabulary.shared.wordList.terms.map(Self.word)]
    }

    /// `POST /v1/voice/words` with `{term, misheard}`: adds a term, or merges the forms into the entry with the same spelling.
    package func addWord(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        VoiceVocabulary.shared.wordList.add(try Self.termText(body["term"]), misheard: try Self.cleanedForms(body["misheard"] ?? []))
        return try wordList()
    }

    /// `PATCH /v1/voice/words/:id` with `{term, misheard}`. A rename onto another entry's spelling is `409`.
    package func updateWord(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let list = VoiceVocabulary.shared.wordList
        guard list.terms.contains(where: { $0.id == id }) else { throw RemoteFailure(status: 404, code: "not_found", message: "no word \"\(id)\"") }
        guard list.update(id: id, term: try Self.termText(body["term"]), misheard: try Self.cleanedForms(body["misheard"] ?? [])) else {
            throw RemoteFailure(status: 409, code: "conflict", message: "another entry has that spelling")
        }
        return try wordList()
    }

    /// `DELETE /v1/voice/words/:id`.
    package func removeWord(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        VoiceVocabulary.shared.wordList.remove(id: id)
        return try wordList()
    }

    // MARK: Project rules

    /// `PUT /v1/settings/project-rules` with `{rules: [{pattern, project}]}`: replaces the rules that name projects in the time ledger. A
    /// blank or repeated pattern is dropped and at most 50 stay. Answers the saved list.
    package func setProjectRules(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let list = body["rules"] as? [[String: Any]] else { throw RemoteFailure.invalid("rules must be a list of {pattern, project}") }
        let rules = try list.map { item -> Config.Review.ProjectRule in
            guard let pattern = item["pattern"] as? String, let project = item["project"] as? String else {
                throw RemoteFailure.invalid("every rule needs a pattern and a project")
            }
            guard pattern.count <= 200, project.count <= 100 else { throw RemoteFailure.invalid("a rule is too long") }
            return Config.Review.ProjectRule(pattern: pattern, project: project)
        }
        api.settings.update { $0.review.projectRules = rules; $0.review = $0.review.normalized() }
        return ["rules": api.settings.config.review.projectRules.map { ["pattern": $0.pattern, "project": $0.project] }]
    }

    // MARK: Screen status extras

    /// `GET /v1/settings/screen`: what the Mac's Screen page shows that `GET /v1/screen/status` does not. `last_skip` is why the last
    /// capture was skipped (null when none was, or the host has no capture), and `actions` are the latest 20 desktop actions agents
    /// took, newest first, each `{title, at, line}`. `actions` is empty on a host with no desktop control, which `host.desktop_control`
    /// says.
    package func screenSettingsState() throws -> [String: Any] {
        try requireDesktop()
        let actions: [[String: Any]] = (api.desktopLog?() ?? []).prefix(20).map {
            ["title": $0.title, "at": Self.iso($0.at), "line": DesktopLogText.line($0)]
        }
        return ["last_skip": api.screen?.status.lastSkip ?? NSNull(), "actions": actions]
    }

    // MARK: Meeting speakers, stored voices and Keep recordings

    private func recordingMeetings() throws -> MeetingsAPI {
        guard api.meetings.recordingSupported else { throw Self.unavailable("Meeting recording") }
        return api.meetings
    }

    /// `GET /v1/settings/meetings`: what the Mac's Meetings page shows besides the switches. `speakers` are the voices of the last meeting
    /// that have no name (`id`, `name` as the transcript shows it, `seconds`, `line` as a quote, `suggestion`, `has_clip`), `names` are the
    /// names to offer while typing, `voices` are the stored voices (`id`, `name`, `seconds`), and `keep_recordings` is one of `keep_options`.
    /// A host that cannot record answers an empty list and `recording_supported: false`, and Keep recordings still works.
    package func meetingSettingsState() throws -> [String: Any] {
        try requireDesktop()
        let meetings = api.meetings
        let speakers: [[String: Any]] = meetings.speakersToName.map { speaker in
            var row: [String: Any] = ["id": speaker.id, "name": speaker.displayName, "seconds": speaker.seconds, "has_clip": speaker.clip != nil]
            if let line = meetings.sampleLine(for: speaker.id) { row["line"] = line }
            if let suggestion = speaker.suggestion { row["suggestion"] = suggestion }
            return row
        }
        let voices = meetings.voiceprints().map { ["id": $0.id, "name": $0.name, "seconds": $0.seconds] as [String: Any] }
        return [
            "recording_supported": meetings.recordingSupported, "speakers": speakers,
            "names": meetings.knownNames(stored: meetings.storedNames), "voices": voices,
            "voices_locked": meetings.voicesLocked, "has_voice_file": meetings.hasVoiceFile,
            "unreadable_voices": meetings.unreadableVoices,
            "can_regenerate_summary": meetings.canRegenerateSummary, "regenerating_summary": meetings.regeneratingSummary,
            "keep_recordings": meetings.keepRecordings.rawValue,
            "keep_options": KeepRecordings.allCases.map { ["id": $0.rawValue, "label": $0.label] },
        ]
    }

    /// `PUT /v1/settings/meetings/keep-recordings` with `{value}`, one of the ids in `keep_options`.
    package func meetingKeepRecordings(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let text = body["value"] as? String, let keep = KeepRecordings(rawValue: text) else {
            throw RemoteFailure.invalid("value must be one of " + KeepRecordings.allCases.map(\.rawValue).joined(separator: ", "))
        }
        guard api.meetings.settingsDatabase != nil else { throw Self.unavailable("Keep recordings") }
        api.meetings.keepRecordings = keep
        return try meetingSettingsState()
    }

    private func speakerID(_ text: String) throws -> Int {
        guard let id = Int(text) else { throw RemoteFailure.invalid("a speaker id is a number") }
        return id
    }

    /// `POST /v1/settings/meetings/speakers/:id` with `{name}` names the voice, or with `{dismiss: true, mixed}` stops asking about it
    /// (`mixed` says two people share the voice).
    package func meetingSpeakerAnswer(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let meetings = try recordingMeetings()
        let speaker = try speakerID(id)
        if body["dismiss"] as? Bool == true {
            try failing { try meetings.dismissSpeaker(DismissSpeakerRequest(speaker: speaker, mixed: body["mixed"] as? Bool ?? false)) }
        } else if let name = body["name"] as? String {
            try failing { try meetings.nameSpeaker(NameSpeakerRequest(speaker: speaker, name: name)) }
        } else {
            throw RemoteFailure.invalid("send name, or dismiss: true")
        }
        return try meetingSettingsState()
    }

    /// `GET /v1/settings/meetings/speakers/:id/clip`: the 3 to 5 seconds of the voice the Mac plays beside "Who is this?", as `{wav}` in
    /// base64 for the desktop app to play. The host plays nothing.
    package func meetingSpeakerClip(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        let meetings = try recordingMeetings()
        let wanted = try speakerID(id)
        guard let clip = meetings.speakersToName.first(where: { $0.id == wanted })?.clip, let file = try? Data(contentsOf: clip.url) else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no clip for speaker \(wanted)")
        }
        let samples = WAV.samples(of: file)
        let part = clip.playable
        let first = min(samples.count, max(0, Int(part.start * Double(WAV.sampleRate))))
        let last = min(samples.count, first + Int(part.length * Double(WAV.sampleRate)))
        guard last > first else { throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no clip for speaker \(wanted)") }
        return ["wav": WAV.encode(Array(samples[first..<last])).base64EncodedString(), "seconds": Double(last - first) / Double(WAV.sampleRate)]
    }

    /// `POST /v1/settings/meetings/regenerate-summary`: summarises the last meeting again with the names given, as the Mac's button does.
    package func meetingRegenerateSummary() throws -> [String: Any] {
        try requireDesktop()
        let meetings = try recordingMeetings()
        guard meetings.canRegenerateSummary else { throw RemoteFailure(status: 409, code: APIError.Code.conflict.rawValue, message: "there is no summary to write again") }
        meetings.regenerateSummary()
        return try meetingSettingsState()
    }

    /// `PATCH /v1/settings/meetings/voices/:id` with `{name}`: renames a stored voice and the speaker in its past meetings.
    package func meetingVoiceRename(_ id: String, _ body: [String: Any]) async throws -> [String: Any] {
        try requireDesktop()
        let meetings = try recordingMeetings()
        guard let name = body["name"] as? String else { throw RemoteFailure.invalid("name is required") }
        do { try await meetings.renameVoice(id, to: name) } catch { throw RemoteFailure(error) }
        return try meetingSettingsState()
    }

    /// `DELETE /v1/settings/meetings/voices/:id`: forgets one stored voice.
    package func meetingVoiceForget(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        let meetings = try recordingMeetings()
        try failing { try meetings.forgetVoice(id) }
        return try meetingSettingsState()
    }

    /// `GET /v1/settings/meetings/voice-key`: the key that seals the stored voices, as `{key}` text, for "Copy voice key". The route is for a
    /// desktop app with Full control, and nothing logs the answer. A phone cannot ask.
    package func meetingVoiceKey() throws -> [String: Any] {
        try requireDesktop()
        guard let key = try recordingMeetings().voiceKeyText() else { throw Self.unavailable("The voice key") }
        return ["key": key]
    }

    /// `PUT /v1/settings/meetings/voice-key` with `{key}`: the key of the computer the voices came from. Answers the Meetings state and
    /// `{opened, terms}` in `result`.
    package func meetingEnterVoiceKey(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let text = body["key"] as? String else { throw RemoteFailure.invalid("key is required") }
        var answer: [String: Any]
        switch try recordingMeetings().enterVoiceKey(text) {
        case .notAKey: throw RemoteFailure.invalid("That is not a voice key. Copy it again on the other computer.")
        case .sameKey: throw RemoteFailure.invalid("This computer uses that key already.")
        case .wrongKey: throw RemoteFailure.invalid("That key opens none of the voices here. Copy the key from the computer the voices came from.")
        case .unavailable: throw Self.unavailable("The voice key")
        case .installed(let voices):
            answer = try meetingSettingsState()
            answer["result"] = ["opened": voices, "terms": 0]
        case .opened(let voices, let terms):
            answer = try meetingSettingsState()
            answer["result"] = ["opened": voices, "terms": terms]
        }
        return answer
    }

    /// `POST /v1/settings/meetings/voices/forget-all` with `{confirm: true}`.
    package func meetingVoicesForgetAll(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        try Self.requireConfirm(body)
        try recordingMeetings().forgetAllVoices()
        return try meetingSettingsState()
    }

    // MARK: Background jobs host and Mac pairing

    private func jobHostAPI() throws -> JobHostAPI {
        guard let jobHost = api.jobHost else { throw Self.unavailable("The background jobs host") }
        return jobHost
    }

    /// `GET /v1/settings/job-host`: the machines that can run the background jobs and which one does.
    package func jobHostState() throws -> [String: Any] {
        try requireDesktop()
        let jobHost = try jobHostAPI()
        let choices = jobHost.choices()
        var state: [String: Any] = ["runs_jobs": jobHost.runsJobs, "choices": choices.map {
            ["node": $0.node, "name": $0.name, "this_mac": $0.isThisMac, "host": $0.isHost] as [String: Any]
        }]
        // The computer chosen before is gone: its node id, so a client can say so and name the computer that runs the jobs now.
        if let stale = jobHost.staleHost { state["stale_host"] = stale }
        return state
    }

    /// `PUT /v1/settings/job-host` with `{node}`.
    package func jobHostSet(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let jobHost = try jobHostAPI()
        guard let node = body["node"] as? String, jobHost.choices().contains(where: { $0.node == node }) else {
            throw RemoteFailure.invalid("node must name one of the listed machines")
        }
        _ = jobHost.setHost(node)
        return try jobHostState()
    }

    /// `POST /v1/devices/pair-mac` with `{link}`: pairs to another Mac and starts syncing. Answers once the other Mac has allowed it.
    package func pairWithMac(_ body: [String: Any]) async throws -> [String: Any] {
        try requireSameMachine("pairing to another Mac for sync is set up on this computer, and a Mac that pairs here waits for Allow.")
        guard let clients = api.syncClients else { throw Self.unavailable("Syncing with another Mac") }
        guard let text = body["link"] as? String, let link = try? PairingLink(parsing: text) else {
            throw RemoteFailure.invalid("That is not a pairing link. On the other Mac, open Settings, Devices and press Copy pairing link.")
        }
        if link.baseURL.scheme?.lowercased() == "http", !["127.0.0.1", "localhost", "::1"].contains(link.baseURL.host ?? "") {
            throw RemoteFailure.invalid("That link is not encrypted. On the other Mac, set an https address in Settings, Devices, then copy the pairing link again.")
        }
        do {
            let saved = api.settings.config.remote.machineName.trimmingCharacters(in: .whitespacesAndNewlines)
            let peer = try await clients.pair(link, deviceName: saved.isEmpty ? ProcessInfo.processInfo.hostName : saved)
            return ["name": peer.name]
        } catch let refused as SyncClients.Refused {
            throw RemoteFailure.invalid(refused.message)
        }
    }

    // MARK: Speech models

    private func speechModels() throws -> any SpeechModelsControl {
        guard let models = api.speechModels else { throw Self.unavailable("On-device speech") }
        return models
    }

    /// `GET /v1/settings/speech-models`: the on-device models with their state and sizes, the engines that are ready and the languages.
    package func speechModelsState() throws -> [String: Any] {
        try requireDesktop()
        let models = try speechModels()
        let rows = models.rows
        let missing = rows.filter { $0.required && $0.state != "ready" }
        return [
            "supported": models.supported, "message": models.supported ? NSNull() : models.unsupportedMessage as Any, "preparing": models.preparing,
            "models": rows.map { ["id": $0.id, "title": $0.title, "model_name": $0.modelName, "state": $0.state, "fraction": $0.fraction,
                                  "message": $0.message ?? NSNull(), "bytes_on_disk": $0.bytesOnDisk, "estimated_bytes": $0.estimatedBytes,
                                  "required": $0.required] as [String: Any] },
            "ready": missing.isEmpty, "downloading": rows.contains { $0.state == "downloading" },
            "total_bytes": rows.reduce(Int64(0)) { $0 + $1.bytesOnDisk },
            "missing_bytes": missing.reduce(Int64(0)) { $0 + $1.estimatedBytes },
            "engines": models.engines.map { ["id": $0.id, "name": $0.name] },
        ]
    }

    private func modelID(_ body: [String: Any], in models: any SpeechModelsControl) throws -> String? {
        guard let id = body["id"] else { return nil }
        guard let text = id as? String, models.rows.contains(where: { $0.id == text }) else { throw RemoteFailure.invalid("id must name one of the models") }
        return text
    }

    /// `POST /v1/settings/speech-models/download` with an optional `{id}`: starts the download of that model, or of every missing one.
    package func speechModelsDownload(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let models = try speechModels()
        models.download(try modelID(body, in: models))
        return try speechModelsState()
    }

    /// `POST /v1/settings/speech-models/cancel`: stops a running download. What was fetched stays, so the next one resumes.
    package func speechModelsCancel() throws -> [String: Any] {
        try requireDesktop()
        try speechModels().cancel()
        return try speechModelsState()
    }

    /// `POST /v1/settings/speech-models/remove` with `{confirm: true}` and an optional `{id}`: deletes that model, or all of them.
    package func speechModelsRemove(_ body: [String: Any]) async throws -> [String: Any] {
        try requireDesktop()
        try Self.requireConfirm(body)
        let models = try speechModels()
        await models.remove(try modelID(body, in: models))
        return try speechModelsState()
    }

    /// `POST /v1/settings/speech-models/warm-up` with `{engine}`: loads the engine, as the Mac does after the person picks it.
    package func speechModelsWarmUp(_ body: [String: Any]) async throws -> [String: Any] {
        try requireDesktop()
        let models = try speechModels()
        guard let engine = body["engine"] as? String, models.engines.contains(where: { $0.id == engine }) else { throw RemoteFailure.invalid("engine must be one that is ready") }
        await models.warmUp(engine: engine)
        return try speechModelsState()
    }

    // MARK: Models (Settings > Models)

    private func modelGroups(_ models: any SpeechModelsControl) -> [ModelsPageGroup] {
        let config = api.settings.config
        return ModelsPage.groups(states: models.modelStates(), bytes: models.modelBytes(), config: config,
                                 desktopOnDevice: DesktopSTT.engine(for: config.desktopControl) == .device, supported: models.supported,
                                 catalog: models.catalog)
    }

    private static func modelRow(_ row: ModelsPageRow) -> [String: Any] {
        var state = "notDownloaded"
        switch row.state {
        case .notDownloaded: break
        case .downloading: state = "downloading"
        case .ready: state = "ready"
        case .failed: state = "failed"
        }
        let rated = row.group != .speakerLabels
        return [
            "id": row.id, "name": row.name, "detail": row.detail, "size_bytes": row.sizeBytes, "state": state, "fraction": row.fraction,
            "message": row.message ?? NSNull(), "runs_on": row.runsOn, "in_use_text": row.inUseText ?? NSNull(), "chosen": row.isChosen,
            "actions": row.actions.map(\.rawValue),
            "memory_text": rated ? row.memoryText : NSNull(),
            "speed_level": rated ? (row.model.speedLevel?.rawValue ?? NSNull()) : NSNull(),
            "ratings": rated ? RatingFocus.codes().map { ["code": $0, "label": row.model.rating(for: $0).label] } : [],
            "delete_confirmation": ModelsPage.deleteConfirmation(row: row) ?? NSNull(),
        ]
    }

    /// `GET /v1/settings/models`: every on-device model grouped by use, as the Mac's Settings > Models lists them. The route only reads
    /// state: nothing downloads until `download` is called.
    package func modelsState() throws -> [String: Any] {
        try requireDesktop()
        let models = try speechModels()
        return Self.modelsJSON(groups: modelGroups(models), supported: models.supported, message: models.unsupportedMessage, preparing: models.preparing)
    }

    /// The body of `GET /v1/settings/models` for these groups.
    package static func modelsJSON(groups: [ModelsPageGroup], supported: Bool, message: String, preparing: Bool) -> [String: Any] {
        [
            "supported": supported, "message": supported ? NSNull() : message as Any, "preparing": preparing,
            "groups": groups.map { group -> [String: Any] in
                ["id": group.id, "title": group.title, "in_use_text": group.inUseText ?? NSNull(), "footer": group.footer, "use_tooltip": group.useTooltip,
                 "rows": group.rows.map(Self.modelRow)]
            },
        ]
    }

    private func modelRowID(_ body: [String: Any], in models: any SpeechModelsControl) throws -> ModelsPageRow {
        guard let id = body["id"] as? String, let row = modelGroups(models).flatMap(\.rows).first(where: { $0.id == id }) else {
            throw RemoteFailure.invalid("id must name one of the models")
        }
        return row
    }

    /// `POST /v1/settings/models/download` with `{id}`: starts the download of that one model.
    package func modelsDownload(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let models = try speechModels()
        models.downloadModel(try modelRowID(body, in: models).id)
        return try modelsState()
    }

    /// `POST /v1/settings/models/cancel` with `{id}`: stops the download of that one model. What was fetched stays.
    package func modelsCancel(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let models = try speechModels()
        models.cancelModel(try modelRowID(body, in: models).id)
        return try modelsState()
    }

    /// `POST /v1/settings/models/delete` with `{id, confirm: true}`: deletes that one model.
    package func modelsDelete(_ body: [String: Any]) async throws -> [String: Any] {
        try requireDesktop()
        try Self.requireConfirm(body)
        let models = try speechModels()
        await models.removeModel(try modelRowID(body, in: models).id)
        return try modelsState()
    }

    /// `POST /v1/settings/models/use` with `{id}`: makes a downloaded model the one speech to text or spoken replies runs on.
    package func modelsUse(_ body: [String: Any]) async throws -> [String: Any] {
        try requireDesktop()
        let models = try speechModels()
        let row = try modelRowID(body, in: models)
        guard row.group != .speakerLabels else { throw RemoteFailure.invalid("speaker labels have no choice to make") }
        guard row.state == .ready else { throw RemoteFailure.invalid("download the model first") }
        let engine = row.model.id
        if row.group == .speechToText {
            api.settings.update { $0.voice.transcriptionModel = engine }
            await models.warmUp(engine: engine.rawValue)
        } else {
            api.settings.update { $0.speech.choose(onDeviceModel: engine) }
            await models.speechModelChosen(engine: engine.rawValue)
        }
        return try modelsState()
    }

    // MARK: Telegram

    private func telegramBridge() throws -> TelegramBridge {
        guard let bridge = api.telegram else { throw Self.unavailable("Telegram") }
        return bridge
    }

    private static func telegramUser(_ id: Int64, _ name: String, _ username: String?) -> [String: Any] {
        ["id": id, "name": name, "username": username ?? NSNull()]
    }

    /// `GET /v1/settings/telegram`: what the Mac's Telegram accordion shows. The token is never in it, only whether one is saved.
    package func telegramState() throws -> [String: Any] {
        try requireDesktop()
        let bridge = try telegramBridge()
        let config = api.settings.config.telegram
        var status: [String: Any]
        switch bridge.status {
        case .off: status = ["state": "off"]
        case .connecting: status = ["state": "connecting"]
        case .polling(let bot): status = ["state": "connected", "bot": bot]
        case .error(let message, let date): status = ["state": "failed", "message": message, "at": Int(date.timeIntervalSince1970)]
        }
        return ["enabled": config.enabled, "status": status, "has_token": bridge.hasToken, "keychain_access_needed": bridge.keychainAccessNeeded,
                "pending": bridge.pending.map { Self.telegramUser($0.user.id, $0.user.displayName, $0.user.username) },
                "users": config.allowedUsers.map { Self.telegramUser($0.id, $0.name, $0.username) }]
    }

    /// `PUT /v1/settings/telegram/token` with `{token}`: stores the bot token in the host's secret store. An empty token removes it.
    package func telegramSaveToken(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let bridge = try telegramBridge()
        guard let token = body["token"] as? String, token.count <= 512 else { throw RemoteFailure.invalid("token must be text of up to 512 characters") }
        guard bridge.saveToken(token) else { throw RemoteFailure(status: 500, code: APIError.Code.failed.rawValue, message: "the host could not store the token") }
        return try telegramState()
    }

    /// `POST /v1/settings/telegram/test`: asks Telegram who the saved token belongs to.
    package func telegramTest() async throws -> [String: Any] {
        try requireDesktop()
        switch await (try telegramBridge()).test() {
        case .success(let name): return ["ok": true, "message": "Connected as \(name)"]
        case .failure(let error): return ["ok": false, "message": error.localizedDescription]
        }
    }

    /// `POST /v1/settings/telegram/pending/:id/allow` and `/deny`.
    package func telegramDecide(_ id: String, allow: Bool) throws -> [String: Any] {
        try requireDesktop()
        let bridge = try telegramBridge()
        guard let user = Int64(id), bridge.pending.contains(where: { $0.id == user }) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "no pairing request from \"\(id)\"")
        }
        if allow { bridge.allow(user) } else { bridge.deny(user) }
        return try telegramState()
    }

    /// `POST /v1/settings/telegram/users` with `{id}`: allows a user by their Telegram id.
    package func telegramAddUser(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let bridge = try telegramBridge()
        guard let number = body["id"] as? NSNumber, !number.isJSONBoolean, number.int64Value > 0, number.doubleValue == Double(number.int64Value) else {
            throw RemoteFailure.invalid("id must be a Telegram user id, a whole number above 0")
        }
        bridge.addUser(id: number.int64Value)
        return try telegramState()
    }

    /// `DELETE /v1/settings/telegram/users/:id`.
    package func telegramRemoveUser(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        let bridge = try telegramBridge()
        guard let user = Int64(id) else { throw RemoteFailure.invalid("id must be a Telegram user id") }
        bridge.removeUser(id: user)
        return try telegramState()
    }

    /// Adds the desktop sections to the phone's settings object. A section both have, such as `tasks`, keeps the phone's keys and gains the others.
    package static func merged(_ phone: [String: Any], _ desktop: [String: Any]) -> [String: Any] {
        phone.merging(desktop) { a, b in
            guard var left = a as? [String: Any], let right = b as? [String: Any] else { return a }
            left.merge(right) { x, _ in x }
            return left
        }
    }

    // MARK: Memory, voice, journal and screen actions

    package static func unavailable(_ what: String) -> RemoteFailure {
        RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "\(what) is not available on this host")
    }

    /// A destructive route does nothing unless the body says `"confirm": true`.
    private static func requireConfirm(_ body: [String: Any]) throws {
        guard let confirm = body["confirm"] as? NSNumber, confirm.isJSONBoolean, confirm.boolValue else {
            throw RemoteFailure.invalid("send \"confirm\": true to do this")
        }
    }

    private func memory() throws -> MemoryAPI {
        guard let memory = api.memory else { throw Self.unavailable("memory") }
        return memory
    }

    /// `POST /v1/memory/facts` with `{page, text}`: the Mac's own way to add a fact to a page (`me` is the user's page).
    package func addFact(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let page = (body["page"] as? String)?.trimmingCharacters(in: .whitespaces), !page.isEmpty, page.count <= 200,
              let text = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 2000 else {
            throw RemoteFailure.invalid("page and text are required")
        }
        switch try memory().addClaim(text, to: page) {
        case .success(let claim): return ["ref": claim.ref, "page": claim.entity, "text": claim.text]
        case .failure(let failure): throw RemoteFailure.invalid(failure.message)
        }
    }

    // MARK: Notifications

    /// `GET /v1/notifications?type=&source=`: the Mac's Notifications section. `{notifications: [{id, created, source, type, title, summary, read,
    /// read_at?, link_count}], unread, sources, types: [{id, title}]}`, newest first, filtered as the Type and Source menus are.
    package func notificationList(type: String?, source: String?) async throws -> [String: Any] {
        try requireDesktop()
        var kind: NotificationType?
        if let type, !type.isEmpty {
            guard let parsed = NotificationType(rawValue: type) else { throw RemoteFailure.invalid("unknown type \(type)") }
            kind = parsed
        }
        let list = await api.notifications.list(ListNotificationsRequest(source: source?.isEmpty == false ? source : nil, type: kind))
        return ["notifications": list.notifications.map { $0.json(full: false) }, "unread": list.unread, "sources": await api.notifications.sources(),
                "types": NotificationType.allCases.map { ["id": $0.rawValue, "title": $0.title] }]
    }

    /// `GET /v1/notifications/:id`: one notification in full, with its public `notif_` id as `ref`.
    package func notificationDetail(_ id: String) async throws -> [String: Any] {
        try requireDesktop()
        let item: NotificationItem
        do { item = try await api.notifications.get(id) } catch { throw RemoteFailure(error) }
        var out: [String: Any] = ["notification": item.json(full: true)]
        if let ref = api.notifications.refs([id])[id] { out["ref"] = ref }
        return out
    }

    /// `POST /v1/notifications/:id/read`.
    package func markNotificationRead(_ id: String) async throws -> [String: Any] {
        try requireDesktop()
        do { try await api.notifications.markRead(id) } catch { throw RemoteFailure(error) }
        return ["read": true]
    }

    /// `POST /v1/notifications/read-all`.
    package func markAllNotificationsRead() throws -> [String: Any] {
        try requireDesktop()
        api.notifications.markAllRead()
        return ["unread": 0]
    }

    // MARK: Dashboards

    /// `DELETE /v1/dashboards/:id`: the dashboard menu's "Delete dashboard". Its icon and saved data go, and automations that post to it stop.
    package func deleteDashboard(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        guard api.dashboards.list().contains(where: { $0.id == id }) else { throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no dashboard \(id)") }
        try api.dashboards.delete(id, agent: nil)
        return ["deleted": true]
    }

    /// `POST /v1/dashboards/:id/reset-approval`: the Capabilities sheet's "Ask again". Every decision on the dashboard is forgotten, so it
    /// waits for Approve or Deny as a new one does. Answers the dashboard as the list shows it. A dashboard another Mac runs refuses it.
    package func resetDashboardApproval(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        return try RemoteDashboards(api: api).resetApproval(id)
    }

    /// `GET /v1/dashboards/:id/script`: where the dashboard's code is on this machine, for the menu's "Edit code". The app opens it in
    /// the person's editor, as the Mac does, so this is for the local desktop only.
    package func dashboardScript(_ id: String) throws -> [String: Any] {
        try requireDesktop()
        guard let file = api.dashboards.scriptFile(id) else { throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no dashboard \(id)") }
        return ["path": file.path]
    }

    // MARK: Screen

    /// `GET /v1/screen/recent?limit=`: the Mac's Screen list, the newest captures one by one. `{captures: [{id, app, window, url, text, time}],
    /// count, last_capture, enabled, retention_days}`. `text` is the first line of the stored text, which was redacted when it was stored.
    package func screenRecent(limit: Int, device: String? = nil) async throws -> [String: Any] {
        try requireDesktop()
        guard let screen = api.screen else { throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "screen capture is not available on this host") }
        screen.refreshStatus()
        let count = min(max(limit, 1), 100)
        let recent = if let device, !device.isEmpty { await screen.recent(limit: count, device: device) } else { await screen.recent(limit: count) }
        let c = api.settings.config.screenCapture
        var out: [String: Any] = [
            "captures": recent.map { capture -> [String: Any] in
                var row: [String: Any] = ["id": capture.id, "app": capture.appName, "window": capture.window, "time": Self.iso(capture.at),
                                          "text": capture.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""]
                if let url = capture.url { row["url"] = url }
                if let device = capture.device { row["device"] = device }
                return row
            },
            "count": screen.status.captureCount, "enabled": c.enabled, "retention_days": c.retentionDays]
        if let last = screen.status.lastCapture { out["last_capture"] = Self.iso(last) }
        return out
    }

    /// `POST /v1/screen/captures`: text a desktop app on another computer read on its own screen, and the active time it measured.
    /// `{captures: [{at, app_id, app_name, title?, url?, trigger, lines, input_lines?}], spans?: [{id, start, end, app_id, app_name, title?,
    /// url?}]}`, at most `ScreenAPI.maxIngestCaptures` captures and `ScreenAPI.maxIngestSpans` spans. A call may carry spans and no captures.
    /// They pass the pause, the app deny lists, the private window and address checks again, and the store redacts them again. `device`
    /// is the paired device's name from this server's own record, never a name in the body, and `deviceID` is its id, which goes in front of
    /// each span id. Answers `{stored, unchanged, skipped, spans_stored}`, with `enabled: false` when screen capture is off on this host.
    package func ingestScreenCaptures(_ body: [String: Any], device: String, deviceID: String? = nil) async throws -> [String: Any] {
        try requireDesktop()
        guard let screen = api.screen else { throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "screen capture is not available on this host") }
        let spanItems = body["spans"] as? [[String: Any]] ?? []
        if body["spans"] != nil, !(body["spans"] is [[String: Any]]) { throw RemoteFailure.invalid("spans must be a list") }
        guard let items = body["captures"] as? [[String: Any]] ?? (spanItems.isEmpty ? nil : []) else { throw RemoteFailure.invalid("captures is required") }
        guard items.count <= ScreenAPI.maxIngestCaptures else { throw RemoteFailure.invalid("a call takes at most \(ScreenAPI.maxIngestCaptures) captures") }
        guard spanItems.count <= ScreenAPI.maxIngestSpans else { throw RemoteFailure.invalid("a call takes at most \(ScreenAPI.maxIngestSpans) spans") }
        var captures: [ClientCapture] = []
        for (index, item) in items.enumerated() {
            guard let app = item["app_id"] as? String, !app.isEmpty else { throw RemoteFailure.invalid("captures[\(index)].app_id is required") }
            guard let trigger = item["trigger"] as? String else { throw RemoteFailure.invalid("captures[\(index)].trigger is required") }
            guard let lines = item["lines"] as? [String] else { throw RemoteFailure.invalid("captures[\(index)].lines is required") }
            let at = (item["at"] as? String).flatMap { Self.parseISO($0) }
            // The sender's clock may be wrong or lie: a time in the future or older than a day is the server's time.
            let now = Date()
            let when = at.flatMap { $0 <= now.addingTimeInterval(60) && $0 >= now.addingTimeInterval(-86_400) ? $0 : nil }
            captures.append(ClientCapture(app: app, appName: (item["app_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? app,
                                          title: item["title"] as? String, url: item["url"] as? String, trigger: trigger, lines: lines,
                                          inputLines: item["input_lines"] as? [String], at: when ?? now, redacted: true))
        }
        // An empty name, or the words that mean the server's own computer in a search, would label these as the server's own.
        let label = CaptureStore.deviceLabel(device)
        // Two computers may send the same span id, and one computer can be paired twice. The paired device's id keeps them apart.
        let prefix = (deviceID?.isEmpty == false ? deviceID! : label) + ":"
        var spans: [ClientSpan] = []
        for (index, item) in spanItems.enumerated() {
            guard let id = item["id"] as? String, !id.isEmpty else { throw RemoteFailure.invalid("spans[\(index)].id is required") }
            guard let app = item["app_id"] as? String, !app.isEmpty else { throw RemoteFailure.invalid("spans[\(index)].app_id is required") }
            guard let start = (item["start"] as? String).flatMap({ Self.parseISO($0) }) else { throw RemoteFailure.invalid("spans[\(index)].start is required, in ISO 8601") }
            guard let end = (item["end"] as? String).flatMap({ Self.parseISO($0) }) else { throw RemoteFailure.invalid("spans[\(index)].end is required, in ISO 8601") }
            spans.append(ClientSpan(id: prefix + id, start: start, end: end, app: app, appName: (item["app_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? app,
                                    title: item["title"] as? String ?? "", url: item["url"] as? String))
        }
        let batch: ScreenIngestBatch
        do { batch = try await screen.ingest(captures: captures, spans: spans, device: label) } catch { throw RemoteFailure(error) }
        var out: [String: Any] = ["stored": batch.result.stored, "unchanged": batch.result.unchanged, "skipped": batch.result.skipped, "spans_stored": batch.spansStored]
        if !batch.enabled { out["enabled"] = false }
        return out
    }

    private static func parseISO(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            formatter.formatOptions = options
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    // MARK: Meetings

    /// The meeting from the list in memory. Before the first load has finished the request waits for it, and never answers from an empty
    /// list. A request does not reload: a change event (sync, a recording, an import) starts the reload.
    private func transcriptRecord(_ id: String) async throws -> MeetingRecord {
        await api.meetings.loaded()
        guard let record = api.meetings.meetings.first(where: { $0.id == id }) else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no meeting with id \"\(id)\"")
        }
        return record
    }

    /// `GET /v1/meetings/details`: the Transcripts list with what the Mac's rows and page show beyond `GET /v1/meetings`. For each meeting
    /// `{id, date, preview, title, ref, room, active, has_summary, has_transcript, device: {name, symbol}, folder, audio: {state, device},
    /// can_ask, regenerate_blocked, summary_blocked, can_delete, suggestions: {title, speakers}}`. Then `regeneration: {id, label}`, `import: {stage, error}`,
    /// `errors` (why a rebuild failed, by meeting id) and `import_extensions`.
    package func meetingDetails() async throws -> [String: Any] {
        try requireDesktop()
        let meetings = api.meetings
        await meetings.loaded()
        await meetings.loadKeepRecordings()
        let active = meetings.activeFolder
        let infos = Dictionary(meetings.infos().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows: [[String: Any]] = meetings.meetings.map { record in
            var row: [String: Any] = ["id": record.id, "date": Self.iso(record.date), "preview": record.preview, "room": record.isRoom,
                                      "active": record.folder == active, "has_summary": record.hasSummary, "has_transcript": record.hasTranscript,
                                      "folder": record.folder.path, "can_ask": record.hasChatFiles,
                                      "can_delete": record.folder != active && meetings.regenerationID != record.id]
            if let title = record.title { row["title"] = title }
            if let ref = infos[record.id]?.ref { row["ref"] = ref }
            if let device = record.device { row["device"] = ["name": device.name, "symbol": device.symbol] }
            switch meetings.audioState(record) {
            case .none: row["audio"] = ["state": "none"]
            case .ready: row["audio"] = ["state": "ready"]
            case .removed: row["audio"] = ["state": "removed"]
            case .waiting(let device): row["audio"] = ["state": "waiting", "device": device]
            }
            if let reason = meetings.regenerationBlocked(record.id) { row["regenerate_blocked"] = reason }
            if let reason = meetings.regenerationBlocked(record.id, mode: .summaryOnly) { row["summary_blocked"] = reason }
            if record.isRoom, let found = try? meetings.suggestions(record.id), !found.isEmpty {
                var suggestions: [String: Any] = ["speakers": found.speakers]
                if let title = found.title { suggestions["title"] = title }
                row["suggestions"] = suggestions
            }
            return row
        }
        var out: [String: Any] = ["meetings": rows, "errors": meetings.regenerationErrors, "import_extensions": meetings.importExtensions]
        if let id = meetings.regenerationID { out["regeneration"] = ["id": id, "label": meetings.regenerationProgress?.label ?? ""] }
        var importing: [String: Any] = [:]
        if let stage = meetings.importStage { importing["stage"] = stage }
        if let error = meetings.importError { importing["error"] = error }
        out["import"] = importing
        return out
    }

    /// `GET /v1/meetings/:id/audio`: the meeting's compressed audio (`audio/mp4`), made from the recording first when this host recorded it.
    package func meetingAudio(_ id: String) async throws -> Data {
        try requireDesktop()
        _ = try await transcriptRecord(id)
        let url: URL
        do { url = try await api.meetings.audioFile(id) } catch { throw RemoteFailure(error) }
        return try await MeetingImportFile.read(url)
    }

    /// `POST /v1/meetings/:id/title` with `{title}`, `POST /v1/meetings/:id/speaker` with `{label, name}` and
    /// `POST /v1/meetings/:id/suggestions/dismiss`: what the Mac's Suggestions card does.
    package func meetingSuggestion(_ id: String, action: String, _ body: [String: Any]) async throws -> [String: Any] {
        try requireDesktop()
        _ = try await transcriptRecord(id)
        func text(_ key: String) throws -> String {
            guard let value = (body[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, value.count <= 200 else {
                throw RemoteFailure.invalid("\(key) is required")
            }
            return value
        }
        let meetings = api.meetings
        do {
            switch action {
            case "title": try meetings.acceptTitle(id, title: try text("title"))
            case "speaker": try await meetings.acceptSpeakerSuggestion(id, label: try text("label"), name: try text("name"))
            default: try meetings.dismissSuggestions(id)
            }
        } catch { throw RemoteFailure(error) }
        return ["id": id]
    }

    private func pageDetail(_ ref: String) throws -> MemoryDetail {
        guard let detail = try memory().detail(ref) else { throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no page with that id") }
        return detail
    }

    /// `GET /v1/memory/pages/:ref/details`: what the Mac's page shows beyond `GET /v1/memory/pages/:ref`. `{name, markdown, relation,
    /// user_name, duplicates: [{id, name, facts}]}`. `markdown` is what Export page saves, `relation` the "Your ..." line, `user_name` the
    /// name on the About me page, and `duplicates` the pages that may be the same one.
    package func memoryPageDetails(_ ref: String) throws -> [String: Any] {
        try requireDesktop()
        let detail = try pageDetail(ref)
        var out: [String: Any] = ["name": detail.title, "markdown": detail.markdown,
                                  "duplicates": detail.possibleDuplicates.map { ["id": $0.page, "name": $0.name, "facts": $0.facts] }]
        if let relation = detail.relationLabel { out["relation"] = relation }
        if detail.entity.type == .me, let name = try memory().userIdentity().name { out["user_name"] = name }
        return out
    }

    /// `POST /v1/memory/pages/:ref/rename` with `{name}`. On the About me page it sets the user's name, and an empty name clears it. On
    /// another page it renames the page and keeps the old name as an alias.
    package func renameMemoryPage(_ ref: String, _ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        let name = (body["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = try pageDetail(ref)
        let memory = try memory()
        if detail.entity.type == .me {
            switch memory.setUserName(name) {
            case .success(let user): return ["name": user.name ?? ""]
            case .failure(let failure): throw RemoteFailure.invalid(failure.message)
            }
        }
        guard !name.isEmpty else { throw RemoteFailure.invalid("name is required") }
        switch memory.renamePage(detail.entity.id, to: name) {
        case .success(let entity): return ["name": entity.name]
        case .failure(let failure): throw RemoteFailure.invalid(failure.message)
        }
    }

    /// `POST /v1/memory/pages/:ref/merge` with `{pages: [page ids]}`: merges those pages of the same type into this one.
    package func mergeMemoryPages(_ ref: String, _ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let others = body["pages"] as? [String], !others.isEmpty, others.count <= 50, others.allSatisfy({ !$0.isEmpty && $0.count <= 200 }) else {
            throw RemoteFailure.invalid("pages must list the pages to merge")
        }
        let detail = try pageDetail(ref)
        switch try memory().mergePages(others, into: detail.entity.id) {
        case .success(let merge): return ["kept": merge.kept.ref, "facts": merge.facts, "merged": merge.merged.map { ["name": $0.name, "facts": $0.facts, "links": $0.links] }]
        case .failure(let failure): throw RemoteFailure.invalid(failure.message)
        }
    }

    /// `POST /v1/memory/facts/:ref/edit` with `{text}`: replaces one fact's text.
    package func editMemoryFact(_ ref: String, _ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let text = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 2000 else {
            throw RemoteFailure.invalid("text is required")
        }
        let memory = try memory()
        guard let claim = memory.claim(ref: ref) else { throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no fact with that id") }
        switch memory.editClaim(claim.id, to: text) {
        case .success(let edited): return ["ref": edited.ref, "text": edited.text]
        case .failure(let failure): throw RemoteFailure.invalid(failure.message)
        }
    }

    /// `POST /v1/memory/user/remove` with `{value}`: removes a wrong alias or address from the About me page, and it is not learned again.
    package func removeFromMemoryUser(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        guard let value = (body["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, value.count <= 200 else {
            throw RemoteFailure.invalid("value is required")
        }
        return ["removed": try memory().removeFromUser(value)]
    }

    /// `POST /v1/memory/cleanup`: the Mac's "Clean up". Looks for notes on the wrong page and duplicate pages and answers what it would change:
    /// `{proposals: [{id, title, detail}], model_failed}`. Nothing changes until `/apply`. Desktop only, because it spends the host's agent quota.
    package func memoryCleanup() async throws -> [String: Any] {
        try requireDesktop()
        let run = await (try memory()).proposeCleanup()
        return ["proposals": run.proposals.map { ["id": $0.id, "title": $0.title, "detail": $0.detail] }, "model_failed": run.modelFailed]
    }

    /// `POST /v1/memory/cleanup/apply` or `/skip` with `{id}`: approves or refuses one proposal of the last run. `apply` answers `{message}`.
    package func memoryCleanup(id body: [String: Any], apply: Bool) throws -> [String: Any] {
        try requireDesktop()
        guard let id = body["id"] as? String, !id.isEmpty else { throw RemoteFailure.invalid("id is required") }
        let memory = try memory()
        let missing = RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no cleanup proposal \"\(id)\"; run the cleanup again")
        if apply {
            switch memory.approveCleanup(id: id) {
            case nil: throw missing
            case .success(let text)?: return ["message": text]
            case .failure(let failure)?: throw RemoteFailure.invalid(failure.message)
            }
        }
        guard memory.skipCleanup(id: id) else { throw missing }
        return ["skipped": id]
    }

    /// `GET /v1/memory/export`: the Markdown of each page, as `{files: [{name, content}]}`. The host writes its own export folder as the
    /// Mac does and reads it back; the desktop app saves the files wherever the person chooses.
    package func exportMemory() throws -> [String: Any] {
        try requireDesktop()
        let folder: URL
        switch try memory().exportMarkdown() {
        case .success(let url): folder = url
        case .failure(let failure): throw RemoteFailure(status: 500, code: APIError.Code.failed.rawValue, message: failure.message)
        }
        var files: [[String: Any]] = []
        let manager = FileManager.default
        let root = folder.resolvingSymlinksInPath().path
        for case let url as URL in manager.enumerator(at: folder, includingPropertiesForKeys: nil)! where url.pathExtension == "md" {
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            files.append(["name": String(url.resolvingSymlinksInPath().path.dropFirst(root.count + 1)), "content": content])
        }
        return ["files": files.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }]
    }

    /// `POST /v1/memory/forget-all` with `{confirm: true}`.
    package func forgetAllMemory(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        try Self.requireConfirm(body)
        try memory().forgetEverything()
        return ["forgotten": true]
    }

    /// `POST /v1/journal/clear` with `{confirm: true}`.
    package func clearJournal(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        try Self.requireConfirm(body)
        guard let journal = api.journal else { throw Self.unavailable("the journal") }
        journal.clear()
        return ["cleared": true]
    }

    /// `POST /v1/screen/captures/delete` with `{confirm: true}`.
    package func deleteCaptures(_ body: [String: Any]) throws -> [String: Any] {
        try requireDesktop()
        try Self.requireConfirm(body)
        guard let screen = api.screen else { throw Self.unavailable("screen capture") }
        screen.clear()
        return ["deleted": true]
    }

    /// `POST /v1/screen/resume`: the phone can pause capture but not resume it, so only the desktop app on this machine may.
    package func resumeScreen() throws -> [String: Any] {
        try requireDesktop()
        guard let screen = api.screen else { throw Self.unavailable("screen capture") }
        screen.resume()
        return ["resumed": true]
    }

    /// What this host can do, for the desktop app's pages to say why a control does nothing.
    package func capabilities() -> [String: Any] {
        ["memory": api.memory != nil, "journal": api.journal != nil, "screen": api.screen != nil,
         "meeting_recording": api.meetings.recordingSupported, "desktop_control": api.desktopLog != nil]
    }

    /// Runs an API call and turns its `APIError` into the route's failure.
    private func failing<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw RemoteFailure(error) }
    }
}
