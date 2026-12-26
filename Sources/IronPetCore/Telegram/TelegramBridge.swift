import Foundation

/// Chat with the pet from Telegram: long-polls the user's bot, accepts messages only from allowed user ids, hands
/// them to the open chat and sends the answer of a Telegram-started turn back.
@MainActor
package final class TelegramBridge: ObservableObject {
    package enum Status: Equatable {
        case off
        case connecting
        case polling(bot: String)
        case error(String, Date)
    }

    package struct Pending: Identifiable, Equatable {
        package init(user: TelegramUser, chat: Int64) {
            self.user = user
            self.chat = chat
        }

        package let user: TelegramUser
        package let chat: Int64
        package var id: Int64 { user.id }
    }

    /// The pieces of state the bridge reads and writes outside itself, so tests can run without config.json.
    package struct Storage {
        package init(
            users: @escaping () -> [Config.Telegram.User],
            add: @escaping (Config.Telegram.User) -> Void,
            remove: @escaping (Int64) -> Void,
            offset: @escaping () -> Int,
            setOffset: @escaping (Int) -> Void
        ) {
            self.users = users
            self.add = add
            self.remove = remove
            self.offset = offset
            self.setOffset = setOffset
        }

        package var users: () -> [Config.Telegram.User]
        package var add: (Config.Telegram.User) -> Void
        package var remove: (Int64) -> Void
        package var offset: () -> Int
        package var setOffset: (Int) -> Void
    }

    @Published package private(set) var status: Status = .off
    @Published package private(set) var pending: [Pending] = []
    @Published package private(set) var hasToken = false
    /// The Keychain would not hand over the token without asking the user, so ironpet did not read it. Settings shows a button
    /// that reads it, and the prompt appears then.
    @Published package private(set) var keychainAccessNeeded = false

    /// A /start from an unknown user needs an Allow or Deny on the Mac.
    package var onPairingRequest: ((Pending) -> Void)?
    /// A pairing request was answered, here or in Settings.
    package var onPairingResolved: ((Int64) -> Void)?

    /// The id of the bubble that asks the person to allow a Telegram user.
    package static func pairingBubbleID(_ user: Int64) -> String { "telegram:\(user)" }

    /// The bubble for an unknown Telegram user who sent /start. Allow adds them; nothing else about them reaches the chat. A phone
    /// cannot press it (`macOnly`), the Mac's own window and the desktop app on this computer can.
    package static func pairingBubble(_ request: Pending, petName: String, allow: @escaping () -> Void, deny: @escaping () -> Void) -> BubbleDraft {
        let user = request.user
        let handle = user.username.map { "@\($0), " } ?? ""
        return BubbleDraft(id: pairingBubbleID(user.id), symbol: "paperplane.fill", tint: .blue,
                           title: "Telegram user \(user.displayName) (\(handle)id \(user.id)) wants to connect",
                           body: "Allow them to chat with \(petName) from Telegram?",
                           actions: [.init("allow", "Allow", style: .primary, run: allow), .init("deny", "Deny", style: .destructive, run: deny)], macOnly: true)
    }

    /// Shows each pairing request as a bubble through `show` and takes it away with `dismiss` when the request is answered, here or in
    /// Settings. For a host with no Announcer of its own.
    package func showPairingRequests(show: @escaping (BubbleDraft) -> Void, dismiss: @escaping (String) -> Void, petName: @escaping () -> String) {
        onPairingRequest = { [weak self] request in
            show(Self.pairingBubble(request, petName: petName(), allow: { self?.allow(request.id) }, deny: { self?.deny(request.id) }))
        }
        onPairingResolved = { id in dismiss(Self.pairingBubbleID(id)) }
    }

    package static let maxPending = 3
    package static let pollTimeout = 30
    package static let typingInterval: TimeInterval = 4

    private let client: TelegramClient
    private weak var host: ChatAPI?
    private var stopListening: (() -> Void)?
    private let tokens: TelegramTokenStore
    private let storage: Storage
    private let petName: () -> String
    private let sleep: (TimeInterval) async throws -> Void
    private let now: () -> Date
    private var pollTask: Task<Void, Never>?
    private var typing: [Int64: Task<Void, Never>] = [:]
    private var outbox: Task<Void, Never>?
    private var denied: Set<Int64> = []
    private var botName: String?
    private let filesDirectory: URL
    private let voiceEnabled: () -> Bool
    /// Turns a voice file's bytes and name into text.
    private let transcribe: @Sendable (Data, String) async throws -> String
    private var inbox: Task<Void, Never>?
    private var inboxPending = 0
    /// Bumps on stop(), so incoming work from before it (a download in flight) is dropped.
    private var epoch = 0
    /// The enable setting, which outlives a stop caused by a missing token.
    private var wanted = false
    private var callbackAnswers: [Task<Void, Never>] = []

    /// An approval sent to Telegram, so the message can be edited when the Mac or Telegram answers it.
    private struct SentApproval {
        let chat: Int64
        let text: String
        var messageID: Int64?
        var outcome: String?
    }
    private var approvalMessages: [UUID: SentApproval] = [:]
    /// Approvals being decided by a Telegram tap right now, to tell them from ones the Mac answered.
    private var applying: Set<UUID> = []

    /// A form shown on Telegram. Its messages are edited when the Mac or Telegram answers it.
    private enum FormSlot: Hashable {
        case header
        case question(Int)
    }

    private struct SentForm {
        let short: Int
        let form: ElicitationForm
        let questions: [TelegramFormQuestion]
        var messages: [Int64: [FormSlot: Int64]] = [:]
        /// Per question: answered or skipped, with the text shown in its message.
        var settled: [Int: String] = [:]
        /// Per question: the options toggled so far in a multi select.
        var picked: [Int: Set<Int>] = [:]
        /// Per question: text typed into its Other box.
        var other: [Int: String] = [:]
        var closed = false
    }
    private var sentForms: [UUID: SentForm] = [:]
    private var nextFormNumber = 1
    private var stopListeningForms: (() -> Void)?
    private var stopListeningBackground: (() -> Void)?

    package init(client: TelegramClient, host: ChatAPI, tokens: TelegramTokenStore, storage: Storage,
         filesDirectory: URL = Paths.telegramFiles,
         voiceEnabled: (() -> Bool)? = nil,
         transcribe: (@Sendable (Data, String) async throws -> String)? = nil,
         voiceKey: VoiceKey = .unsupported,
         petName: @escaping () -> String = { PetName.current },
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         now: @escaping () -> Date = Date.init) {
        self.client = client
        self.host = host
        self.tokens = tokens
        self.storage = storage
        self.filesDirectory = filesDirectory
        self.voiceEnabled = voiceEnabled ?? { SettingsAPI.live.config.voice.enabled }
        self.transcribe = transcribe ?? TelegramVoice.configuredTranscribe(voiceKey: voiceKey)
        self.petName = petName
        self.sleep = sleep
        self.now = now
        // Only turns this bridge sent: the chat reports each turn to the origin that started it.
        stopListening = host.onTurn { [weak self] origin, event in
            guard origin.client == ChatOrigin.telegramClient, let chat = Int64(origin.ref) else { return }
            self?.hostEvent(chat, event)
        }
        stopListeningForms = host.onFormsChanged { [weak self] in
            guard let self else { return }
            self.enqueueIncoming { await self.syncForms() }
        }
        // Permission requests from jobs and automation sessions go to the first allowed user, with the same Approve and Reject buttons.
        // One message per request, so a second user would not be able to edit it.
        stopListeningBackground = host.onBackgroundApproval { [weak self] request, resolved, outcome in
            guard let self else { return }
            if let request {
                if let user = storage.users().first {
                    sendApproval(id: request.id, chat: user.id, title: request.title, detail: request.detail, source: request.source)
                }
            } else if let resolved, let outcome {
                backgroundResolved(id: resolved, outcome: outcome)
            }
        }
    }

    /// Reads the Keychain off the main thread, without a prompt. Called when Settings opens or polling starts, not at launch, so a
    /// user who never turns Telegram on never touches the Keychain.
    package func refreshToken() { Task { await refreshToken(allowingPrompt: false) } }

    /// Reads the token on a background thread, then updates `hasToken` and `keychainAccessNeeded`. With `allowingPrompt` true the
    /// Keychain may ask the user, which blocks only that thread.
    package func refreshToken(allowingPrompt: Bool) async {
        let tokens = tokens
        let read = await Task.detached { tokens.read(allowingPrompt: allowingPrompt) }.value
        switch read {
        case .found: hasToken = true; keychainAccessNeeded = false
        case .missing: hasToken = false; keychainAccessNeeded = false
        case .interactionNeeded: hasToken = false; keychainAccessNeeded = true
        }
    }

    /// The button in Settings → Telegram. Reads the token with the prompt allowed, then starts polling when Telegram is turned on.
    package func grantKeychainAccess() async {
        await refreshToken(allowingPrompt: true)
        // The prompt just ran. Start without another read that forbids prompts, which would fail again when the user chose Allow once.
        if hasToken, wanted, !isRunning { start(tokenChecked: true) }
    }

    package var isRunning: Bool { pollTask != nil }

    package static func backoff(failures: Int) -> TimeInterval {
        min(300, pow(2, Double(max(1, failures))))
    }

    // MARK: Settings actions

    /// Turns polling on or off to match the setting.
    package func setEnabled(_ enabled: Bool) {
        wanted = enabled
        if enabled {
            start()
        } else {
            stop()
            for request in pending { onPairingResolved?(request.id) }
            pending = []
            denied = []
            for user in storage.users() { cancelQueued(chat: user.id) }
        }
    }

    /// Saves the pasted token to the Keychain. A different bot starts with a fresh update offset.
    @discardableResult
    package func saveToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        // A Keychain that needs the user counts as a change: the new token replaces the one that could not be read.
        let changed: Bool
        switch tokens.read(allowingPrompt: false) {
        case .found(let old): changed = trimmed != old
        case .missing: changed = true
        case .interactionNeeded: changed = true
        }
        guard tokens.save(trimmed) else { return false }
        hasToken = !trimmed.isEmpty
        keychainAccessNeeded = false
        if changed {
            storage.setOffset(0)
            botName = nil
            for request in pending { onPairingResolved?(request.id) }
            pending = []
            let restart = isRunning || wanted
            if restart {
                stop()
                if hasToken { start() }
            }
        }
        return true
    }

    /// Asks Telegram who the saved token belongs to.
    package func test() async -> Result<String, TelegramError> {
        do {
            let bot = try await client.getMe()
            return .success("@" + (bot.username ?? bot.displayName))
        } catch let error as TelegramError {
            return .failure(error)
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    package func start(tokenChecked: Bool = false) {
        guard pollTask == nil else { return }
        status = .connecting
        pollTask = Task { [weak self] in
            // The token is read here, off the main thread and without a prompt. A Keychain that needs the user stops the start.
            if !tokenChecked { await self?.refreshToken(allowingPrompt: false) }
            guard let self, !Task.isCancelled else { return }
            if keychainAccessNeeded {
                pollTask = nil
                status = .off
                return
            }
            await pollLoop()
        }
    }

    package func stop() {
        epoch += 1
        pollTask?.cancel()
        pollTask = nil
        for task in typing.values { task.cancel() }
        typing = [:]
        status = .off
    }

    package func allow(_ id: Int64) {
        guard let request = pending.first(where: { $0.id == id }), storage.users().isEmpty else { return }
        pending.removeAll { $0.id == id }
        storage.add(Config.Telegram.User(id: id, name: request.user.displayName, username: request.user.username))
        onPairingResolved?(id)
        // Pairing is for the first user only. Other waiting requests would need a deliberate add in Settings.
        for other in pending { onPairingResolved?(other.id) }
        pending = []
        reply(request.chat, "Connected. Send a message to chat with \(petName()).")
    }

    package func deny(_ id: Int64) {
        guard pending.contains(where: { $0.id == id }) else { return }
        pending.removeAll { $0.id == id }
        denied.insert(id)
        onPairingResolved?(id)
    }

    /// For ids typed by hand in Settings.
    package func addUser(id: Int64) {
        guard !storage.users().contains(where: { $0.id == id }) else { return }
        storage.add(Config.Telegram.User(id: id, name: "Telegram user \(id)", username: nil))
        // A user added by hand ends pairing, like Allow does.
        for other in pending { onPairingResolved?(other.id) }
        pending = []
        onPairingResolved?(id)
    }

    /// Removes an allowed user. Their queued messages are dropped and the answer to a turn in flight is not sent.
    package func removeUser(id: Int64) {
        storage.remove(id)
        stopTyping(id)
        cancelQueued(chat: id)
    }

    private func cancelQueued(chat: Int64) {
        Task { [weak host] in await host?.cancel(from: .telegram(chat: chat)) }
    }

    // MARK: Polling

    private func pollLoop() async {
        var failures = 0
        var offset = storage.offset()
        var skippedBacklog = false
        while !Task.isCancelled {
            do {
                if botName == nil {
                    let bot = try await client.getMe()
                    try Task.checkCancellation()
                    botName = "@" + (bot.username ?? bot.displayName)
                }
                if offset == 0, !skippedBacklog {
                    // A new bot's backlog is old news: skip it instead of running days-old messages through the agent.
                    let last = try await client.getUpdates(offset: -1, timeout: 0)
                    offset = (last.last?.updateId ?? -1) + 1
                    skippedBacklog = true
                    try Task.checkCancellation()
                    if offset > 0 { storage.setOffset(offset) }
                }
                try Task.checkCancellation()
                if failures == 0 { status = .polling(bot: botName ?? "") }
                let updates = try await client.getUpdates(offset: offset, timeout: Self.pollTimeout)
                try Task.checkCancellation()
                failures = 0
                status = .polling(bot: botName ?? "")
                for update in updates { offset = max(offset, update.updateId + 1) }
                handle(updates)
                if !updates.isEmpty { storage.setOffset(offset) }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                failures += 1
                if case TelegramError.noToken = error { botName = nil }
                status = .error((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, now())
                if case TelegramError.api(401, _) = error { botName = nil }
                do { try await sleep(Self.backoff(failures: failures)) } catch { return }
            }
        }
    }

    // MARK: Incoming

    package func handle(_ update: TelegramUpdate) { handle([update]) }

    /// One poll's updates. Photos or documents of one album arrive as separate messages with a shared
    /// `media_group_id`; they become one message to the chat.
    package func handle(_ updates: [TelegramUpdate]) {
        var groups: [[TelegramMessage]] = []
        for update in updates {
            if let callback = update.callbackQuery {
                enqueueIncoming { [self] in await handleCallback(callback) }
            } else if let message = update.message, let from = message.from, from.isBot != true, message.chat.type == "private" {
                if let id = message.mediaGroupId, let last = groups.last?.last, last.mediaGroupId == id, last.from?.id == from.id {
                    groups[groups.count - 1].append(message)
                } else {
                    groups.append([message])
                }
            }
        }
        for group in groups {
            guard let first = group.first, let from = first.from else { continue }
            if storage.users().contains(where: { $0.id == from.id }) {
                handleAllowed(group)
            } else {
                handleStranger(first, from: from)
            }
        }
    }

    private static func command(_ text: String) -> String? {
        guard text.hasPrefix("/") else { return nil }
        let word = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? text
        // A file path such as /Users/me/main.swift is a prompt, not a command.
        guard !word.dropFirst().contains("/") else { return nil }
        return word.split(separator: "@").first.map { String($0).lowercased() }
    }

    /// Someone who is not allowed. The only thing that gets a reaction is /start while nobody is paired yet.
    private func handleStranger(_ message: TelegramMessage, from: TelegramUser) {
        let text = (message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.command(text) == "/start", storage.users().isEmpty, !denied.contains(from.id),
              !pending.contains(where: { $0.id == from.id }), pending.count < Self.maxPending else { return }
        let request = Pending(user: from, chat: message.chat.id)
        pending.append(request)
        onPairingRequest?(request)
        reply(message.chat.id, "Waiting for approval on the Mac.")
    }

    /// Messages from an allowed user. Text goes straight in when nothing is downloading, so messages keep their order;
    /// anything with a file waits in line behind earlier downloads.
    private func handleAllowed(_ group: [TelegramMessage]) {
        guard let first = group.first else { return }
        let chat = first.chat.id
        let media = group.flatMap(TelegramMediaStore.media(in:))
        let text = group.compactMap { ($0.caption ?? $0.text)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        // Telegram's own Reply: the chat gets the original as a structured reply, the same as a Mac reply.
        var quote: ChatReply?
        if let original = group.lazy.compactMap(\.replyToMessage).first,
           let quoted = (original.text ?? original.caption)?.trimmingCharacters(in: .whitespacesAndNewlines), !quoted.isEmpty {
            let sender = original.from?.isBot == true ? petName() : "You"
            quote = .init(itemID: UUID(), sender: sender, text: quoted, date: nil, fromUser: original.from?.isBot != true)
        }
        if media.isEmpty, group.count == 1, !text.isEmpty, let replied = first.replyToMessage?.messageId,
           formQuestion(chat: chat, messageID: replied) != nil {
            enqueueIncoming { [self] in await handleFormReply(text, chat: chat, to: replied) }
            return
        }
        if media.isEmpty {
            if text.isEmpty { return reply(chat, "That kind of message is not supported. Send text, a photo, a file or a voice message.") }
            enqueueIncoming { [self] in await handleText(text, chat: chat, reply: quote) }
        } else {
            enqueueIncoming { [self] in await handleMedia(media, text: text, chat: chat, reply: quote) }
        }
    }

    private func handleText(_ text: String, chat: Int64, reply quote: ChatReply?) async {
        guard let host else { return }
        switch Self.command(text) {
        case "/start":
            reply(chat, "Connected. Send a message to chat with \(petName()).")
        case "/status":
            let status = await host.status()
            let state = status.running ? "busy" + (status.queued > 0 ? " (\(status.queued) queued)" : "") : "idle"
            reply(chat, "Connected. Chat: \(status.title). \(petName()) is \(state).")
        default:
            // Anything else, including /review or a path, is a prompt.
            _ = try? await host.send(SendChatRequest(text: text, origin: .telegram(chat: chat), reply: quote))
        }
    }

    /// Downloads the files, transcribes a voice message, and only then sends one message to the chat. Any failure
    /// replies in Telegram and sends nothing.
    private func handleMedia(_ media: [TelegramMedia], text: String, chat: Int64, reply quote: ChatReply?) async {
        let started = epoch
        // Refuse before downloading anything, so one oversized file does not leave the others half attached.
        for item in media where (item.attachment.fileSize ?? 0) > TelegramMediaStore.maxBytes {
            return reply(chat, TelegramMediaError.tooLarge(name: item.name, bytes: item.attachment.fileSize).localizedDescription)
        }
        let voices = media.filter { $0.kind == .voice }
        if !voices.isEmpty, !voiceEnabled() {
            return reply(chat, "Voice messages need voice notes turned on in Settings → Voice on the Mac.")
        }
        var urls: [URL] = []
        var transcripts: [String] = []
        do {
            for item in media {
                let (data, name) = try await TelegramMediaStore.fetch(item, with: client)
                if item.kind == .voice {
                    let transcript = try await transcribe(data, name)
                    guard !transcript.isEmpty else {
                        return reply(chat, "I could not hear any speech in that voice message.")
                    }
                    transcripts.append(transcript)
                } else {
                    urls.append(try TelegramMediaStore.save(data, name: name, chat: chat, root: filesDirectory))
                }
            }
        } catch let error as TelegramMediaError {
            return reply(chat, error.localizedDescription)
        } catch {
            let what = voices.isEmpty ? "get that file" : "transcribe that voice message"
            return reply(chat, "Could not \(what): \(error.localizedDescription)")
        }
        guard epoch == started, storage.users().contains(where: { $0.id == chat }) else { return }
        for transcript in transcripts { reply(chat, "🎙 \(transcript)") }
        let message = ([text] + transcripts).filter { !$0.isEmpty }.joined(separator: "\n")
        _ = try? await host?.send(SendChatRequest(text: message, origin: .telegram(chat: chat), files: urls, reply: quote))
    }

    /// Runs incoming work one item at a time, in arrival order.
    private func enqueueIncoming(_ work: @escaping @MainActor () async -> Void) {
        inboxPending += 1
        let previous = inbox
        let started = epoch
        inbox = Task { @MainActor [weak self] in
            await previous?.value
            if self?.epoch == started { await work() }
            self?.inboxPending -= 1
        }
    }

    /// A tap on an Approve or Reject button.
    private func handleCallback(_ callback: TelegramCallback) async {
        func answer(_ text: String, alert: Bool = false) {
            // Not on the ordered outbox: Telegram only accepts the answer for a short while.
            callbackAnswers.append(Task { [client] in try? await client.answerCallback(id: callback.id, text: text, alert: alert) })
        }
        guard callback.from.isBot != true, storage.users().contains(where: { $0.id == callback.from.id }) else {
            return answer("Not authorised.", alert: true)
        }
        if let (number, tap) = TelegramFormLayout.parse(callback.data ?? "") {
            guard callback.message?.chat.id == callback.from.id else { return answer("That button is no longer active.") }
            return await handleFormTap(number, tap, chat: callback.from.id, answer: answer)
        }
        let parts = (callback.data ?? "").split(separator: ":").map(String.init)
        guard parts.count == 3, parts[0] == "a", let id = UUID(uuidString: parts[1]), parts[2] == "1" || parts[2] == "0",
              callback.message?.chat.id == callback.from.id, approvalMessages[id]?.chat == callback.from.id else {
            return answer("That button is no longer active.")
        }
        guard let host, await host.approvals().contains(where: { $0.id == id }) else {
            return answer("Already answered.")
        }
        let allow = parts[2] == "1"
        applying.insert(id)
        try? await host.decide(DecideApprovalRequest(id: id, allow: allow))
        applying.remove(id)
        answer(allow ? "Approved." : "Rejected.")
    }

    // MARK: Forms

    private static let formClosed = "This form is no longer open."

    private func formQuestion(chat: Int64, messageID: Int64) -> (id: UUID, index: Int)? {
        for (id, sent) in sentForms where !sent.closed {
            guard let slots = sent.messages[chat] else { continue }
            for (slot, mid) in slots where mid == messageID {
                if case .question(let index) = slot { return (id, index) }
            }
        }
        return nil
    }

    /// Shows new forms and closes the ones the Mac answered. Runs after every change to the chat's forms.
    private func syncForms() async {
        guard let host else { return }
        let open = await host.forms()
        let chats = storage.users().map(\.id)
        for info in open where sentForms[info.id] == nil && !chats.isEmpty {
            sendForm(info, to: chats)
        }
        let openIDs = Set(open.map(\.id))
        for (id, sent) in sentForms where !sent.closed && !openIDs.contains(id) {
            // The form is gone and Telegram did not close it, so the Mac answered it, or the turn ended.
            let outcome: String
            if case .form(let record)? = (try? await host.messages(limit: 1))?.items.last?.kind, record.message == sent.form.message {
                outcome = record.skipped ? "Skipped on the Mac." : "Answered on the Mac."
            } else {
                outcome = "No longer needed: the turn ended."
            }
            closeForm(id, outcome: outcome)
        }
        // Keep the few latest closed forms, so a late tap still gets the right answer.
        let closed = sentForms.filter(\.value.closed).sorted { $0.value.short < $1.value.short }
        for (id, _) in closed.dropLast(10) { sentForms.removeValue(forKey: id) }
    }

    private func sendForm(_ info: ChatFormInfo, to chats: [Int64]) {
        let number = nextFormNumber
        nextFormNumber += 1
        let questions = TelegramFormLayout.questions(info.form)
        sentForms[info.id] = SentForm(short: number, form: info.form, questions: questions)
        let header = TelegramFormLayout.header(info.form, fallback: "\(petName()) has a question for you.")
        for chat in chats {
            sendFormMessage(info.id, chat: chat, slot: .header, text: header,
                            keyboard: [[TelegramButton(text: "Skip form", data: TelegramFormLayout.data(form: number, .skipForm))]])
            for (index, question) in questions.enumerated() {
                sendFormMessage(info.id, chat: chat, slot: .question(index),
                                text: TelegramFormLayout.question(info.form, question, number: index + 1, total: questions.count),
                                keyboard: TelegramFormLayout.keyboard(info.form, question, form: number, picked: []))
            }
        }
    }

    private func sendFormMessage(_ id: UUID, chat: Int64, slot: FormSlot, text: String, keyboard: [[TelegramButton]]) {
        enqueue { [client, weak self] in
            do {
                let messageID = try await client.sendMessage(chat: chat, text: text, html: false, keyboard: keyboard)
                await self?.formMessageSent(id, chat: chat, slot: slot, messageID: messageID)
            } catch {
                await self?.formSendFailed(id, chat: chat)
            }
        }
    }

    private func formMessageSent(_ id: UUID, chat: Int64, slot: FormSlot, messageID: Int64) {
        sentForms[id]?.messages[chat, default: [:]][slot] = messageID
    }

    private func formSendFailed(_ id: UUID, chat: Int64) {
        guard let sent = sentForms[id], !sent.closed, sent.messages[chat]?[.header] == nil else { return }
        sentForms[id]?.closed = true
        reply(chat, "\(petName()) has a question, but it could not be shown here. Answer it on the Mac.")
    }

    /// Edits a form message once Telegram has confirmed it. The sends and edits share one queue, so the id is known by then.
    private func editFormMessage(_ id: UUID, chat: Int64, slot: FormSlot, text: String, keyboard: [[TelegramButton]] = []) {
        enqueue { [client, weak self] in
            guard let messageID = await self?.sentForms[id]?.messages[chat]?[slot] else { return }
            try? await client.editMessage(chat: chat, messageID: messageID, text: String(text.prefix(3900)), keyboard: keyboard)
        }
    }

    private func questionText(_ sent: SentForm, _ index: Int) -> String {
        TelegramFormLayout.question(sent.form, sent.questions[index], number: index + 1, total: sent.questions.count)
    }

    private func answeredText(_ sent: SentForm, _ index: Int) -> String {
        var answer = sent.settled[index] ?? ""
        if let other = sent.other[index] { answer += (answer.isEmpty ? "" : "; ") + "Other: " + other }
        return questionText(sent, index) + "\n\nAnswer: " + answer
    }

    /// Closes a form on Telegram: every question that is still open gets the outcome, and no message keeps its buttons.
    private func closeForm(_ id: UUID, outcome: String) {
        guard var sent = sentForms[id], !sent.closed else { return }
        sent.closed = true
        sentForms[id] = sent
        for chat in sent.messages.keys.sorted() {
            // Answered questions keep their answer.
            for index in sent.questions.indices where sent.settled[index] == nil {
                editFormMessage(id, chat: chat, slot: .question(index), text: questionText(sent, index) + "\n\n" + outcome)
            }
            editFormMessage(id, chat: chat, slot: .header,
                            text: TelegramFormLayout.header(sent.form, fallback: "\(petName()) had a question for you.") + "\n\n" + outcome)
        }
    }

    private func handleFormTap(_ number: Int, _ tap: TelegramFormTap, chat: Int64, answer: (String, Bool) -> Void) async {
        guard let host, let (id, sent) = sentForms.first(where: { $0.value.short == number }), !sent.closed,
              await host.forms().contains(where: { $0.id == id }) else {
            return answer(Self.formClosed, false)
        }
        if tap == .skipForm {
            do { try await host.skipForm(id) } catch { return answer(Self.formClosed, false) }
            closeForm(id, outcome: "Skipped from Telegram.")
            return answer("Skipped.", false)
        }
        let field: Int
        switch tap {
        case .option(let f, _), .skip(let f), .done(let f): field = f
        case .skipForm: return
        }
        guard let index = sent.questions.firstIndex(where: { $0.field == field }), sent.settled[index] == nil else {
            return answer("Already answered.", false)
        }
        let question = sent.questions[index]
        let definition = sent.form.fields[field]
        var value: ElicitationValue?
        var shown = ""
        switch (tap, definition.kind) {
        case (.skip, _):
            guard !definition.required else { return answer("This question needs an answer.", false) }
            shown = "Skipped"
        case (.option(_, let option), .single(let options)) where options.indices.contains(option):
            value = .one(options[option].value)
            shown = options[option].title
        case (.option(_, let option), .boolean) where option == 0 || option == 1:
            value = .flag(option == 1)
            shown = option == 1 ? "Yes" : "No"
        case (.option(_, let option), .multi(let options)) where options.indices.contains(option):
            var picked = sent.picked[index] ?? []
            if picked.contains(option) { picked.remove(option) } else { picked.insert(option) }
            sentForms[id]?.picked[index] = picked
            editFormMessage(id, chat: chat, slot: .question(index), text: questionText(sent, index),
                            keyboard: TelegramFormLayout.keyboard(sent.form, question, form: number, picked: picked))
            return answer("", false)
        case (.done, .multi(let options)):
            let picked = (sent.picked[index] ?? []).sorted()
            if picked.isEmpty {
                guard !definition.required else { return answer("Pick at least one option.", false) }
                shown = "Skipped"
            } else {
                value = .many(picked.map { options[$0].value })
                shown = picked.map { options[$0].title }.joined(separator: ", ")
            }
        default:
            return answer("That button is no longer active.", false)
        }
        do {
            if let value { try await host.answerForm(AnswerFormRequest(id: id, field: definition.id, value: value)) }
        } catch {
            return answer(Self.formClosed, false)
        }
        answer("", false)
        await settle(id, index, shown)
    }

    /// A reply to a question's message: the answer to a text or number field, or the Other box of a select.
    private func handleFormReply(_ text: String, chat: Int64, to messageID: Int64) async {
        guard let host, let (id, index) = formQuestion(chat: chat, messageID: messageID), let sent = sentForms[id],
              await host.forms().contains(where: { $0.id == id }) else { return reply(chat, Self.formClosed) }
        let question = sent.questions[index]
        let definition = sent.form.fields[question.field]
        switch definition.kind {
        case .text, .number:
            guard sent.settled[index] == nil else { return reply(chat, "Already answered.") }
            if case .number(let integer) = definition.kind,
               ElicitationForm(message: "", fields: [definition]).content([definition.id: .text(text)])[definition.id] == nil {
                return reply(chat, integer ? "That is not a whole number. Reply with a whole number, like 3." : "That is not a number. Reply with a number, like 3 or 2.5.")
            }
            do { try await host.answerForm(AnswerFormRequest(id: id, field: definition.id, value: .text(text))) } catch { return reply(chat, Self.formClosed) }
            await settle(id, index, text.trimmingCharacters(in: .whitespacesAndNewlines))
        case .single, .multi:
            guard let other = question.other else { return reply(chat, "Use the buttons on that question.") }
            let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
            do { try await host.answerForm(AnswerFormRequest(id: id, field: sent.form.fields[other].id, value: .text(note))) } catch { return reply(chat, Self.formClosed) }
            sentForms[id]?.other[index] = note
            if sent.settled[index] != nil {
                for chat in sent.messages.keys.sorted() { editFormMessage(id, chat: chat, slot: .question(index), text: answeredText(sentForms[id] ?? sent, index)) }
            } else if !definition.required {
                await settle(id, index, "")
            } else {
                reply(chat, "Saved. Now choose an option on that question.")
            }
        case .boolean:
            reply(chat, "Use the buttons on that question.")
        }
    }

    /// Marks a question answered in every chat, and sends the form once every question is.
    private func settle(_ id: UUID, _ index: Int, _ shown: String) async {
        guard var sent = sentForms[id] else { return }
        sent.settled[index] = shown
        sentForms[id] = sent
        for chat in sent.messages.keys.sorted() { editFormMessage(id, chat: chat, slot: .question(index), text: answeredText(sent, index)) }
        guard sent.settled.count == sent.questions.count, let host else { return }
        do {
            try await host.submitForm(id)
        } catch {
            for chat in sent.messages.keys.sorted() {
                reply(chat, "The answers are not complete yet: a required answer is missing. Answer it on the Mac.")
            }
            return
        }
        closeForm(id, outcome: "Answered.")
    }

    // MARK: Outgoing

    private func hostEvent(_ chat: Int64, _ event: ChatTurnEvent) {
        // In a private chat the chat id is the user id. Nothing goes to someone who was removed.
        guard storage.users().contains(where: { $0.id == chat }) else { return }
        switch event {
        case .queued:
            reply(chat, "\(petName()) is busy on the Mac. Your message is queued.")
        case .started:
            startTyping(chat)
        case .approval(let id, let title, let detail):
            sendApproval(id: id, chat: chat, title: title, detail: detail)
        case .approvalDecided(let id, let outcome):
            approvalDecided(id: id, outcome: outcome)
        case .finished(let text):
            stopTyping(chat)
            send(chat, markdown: text ?? "(\(petName()) finished without a written answer.)")
        case .failed(let message):
            stopTyping(chat)
            reply(chat, "That did not work: \(message)")
        }
    }

    /// Sends the approval with the same title and detail the Mac shows, and Approve and Reject buttons. The Mac
    /// offers no "Always", so there is no such button.
    private func sendApproval(id: UUID, chat: Int64, title: String, detail: String, source: String? = nil) {
        let text = "\(source ?? petName()) wants to: \(title.prefix(500))\n\n\(detail.prefix(2500))"
        approvalMessages[id] = SentApproval(chat: chat, text: text)
        let buttons = [TelegramButton(text: "Approve", data: "a:\(id.uuidString):1"),
                       TelegramButton(text: "Reject", data: "a:\(id.uuidString):0")]
        enqueue { [client, weak self] in
            do {
                let messageID = try await client.sendMessage(chat: chat, text: text, html: false, buttons: buttons)
                await self?.approvalSent(id: id, messageID: messageID)
            } catch {
                await self?.approvalSendFailed(id: id, chat: chat)
            }
        }
    }

    private func approvalSendFailed(id: UUID, chat: Int64) {
        approvalMessages.removeValue(forKey: id)
        reply(chat, "\(petName()) needs an approval, but it could not be shown here. Answer it on the Mac.")
    }

    private func approvalSent(id: UUID, messageID: Int64) {
        guard var sent = approvalMessages[id] else { return }
        sent.messageID = messageID
        approvalMessages[id] = sent
        // Answered before Telegram confirmed the message: edit it now.
        if sent.outcome != nil { editApproval(id) }
    }

    private func approvalDecided(id: UUID, outcome: ChatApprovalOutcome) {
        guard var sent = approvalMessages[id] else { return }
        switch outcome {
        case .allowed: sent.outcome = applying.contains(id) ? "✅ Approved from Telegram." : "Answered on the Mac: allowed."
        case .denied: sent.outcome = applying.contains(id) ? "❌ Rejected from Telegram." : "Answered on the Mac: denied."
        case .ended: sent.outcome = "No longer needed: the turn ended."
        }
        approvalMessages[id] = sent
        if sent.messageID != nil { editApproval(id) }
    }

    /// A background request was answered on another client, timed out, or its run ended.
    private func backgroundResolved(id: UUID, outcome: BackgroundPermissions.Outcome) {
        switch outcome {
        case .answered(let allowed): approvalDecided(id: id, outcome: allowed ? .allowed : .denied)
        case .ended:
            approvalDecided(id: id, outcome: .ended)
        case .timedOut:
            guard var sent = approvalMessages[id] else { return }
            sent.outcome = "Nobody answered in time: the agent was told no."
            approvalMessages[id] = sent
            if sent.messageID != nil { editApproval(id) }
        }
    }

    private func editApproval(_ id: UUID) {
        guard let sent = approvalMessages.removeValue(forKey: id), let messageID = sent.messageID, let outcome = sent.outcome else { return }
        enqueue { [client] in
            try? await client.editMessage(chat: sent.chat, messageID: messageID, text: String(sent.text.prefix(3500)) + "\n\n" + outcome)
        }
    }

    private func startTyping(_ chat: Int64) {
        typing[chat]?.cancel()
        typing[chat] = Task { [client, sleep] in
            while !Task.isCancelled {
                try? await client.sendChatAction(chat: chat)
                do { try await sleep(Self.typingInterval) } catch { return }
            }
        }
    }

    private func stopTyping(_ chat: Int64) {
        typing.removeValue(forKey: chat)?.cancel()
    }

    /// A short plain-text message.
    private func reply(_ chat: Int64, _ text: String) {
        enqueue { [client] in try? await client.sendMessage(chat: chat, text: text, html: false) }
    }

    /// An agent answer: converted to Telegram HTML, split at the message limit, and sent in order. If Telegram
    /// refuses the HTML, that part goes out as plain text.
    private func send(_ chat: Int64, markdown: String) {
        let parts = TelegramFormat.parts(markdown)
        enqueue { [client] in
            for part in parts {
                do {
                    try await client.sendMessage(chat: chat, text: part.html, html: true)
                } catch TelegramError.api(let code, _) where code == 400 {
                    var rest = Substring(part.source)
                    while !rest.isEmpty {
                        try? await client.sendMessage(chat: chat, text: String(rest.prefix(TelegramFormat.limit)), html: false)
                        rest = rest.dropFirst(TelegramFormat.limit)
                    }
                } catch {
                    NSLog("ironpet: could not send a Telegram message: \(error.localizedDescription)")
                    // Sending on would leave a gap in the answer.
                    _ = try? await client.sendMessage(chat: chat, text: "The rest of that answer could not be sent.", html: false)
                    return
                }
            }
        }
    }

    /// Sends run one after another, so a long answer's parts and the replies around it keep their order.
    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = outbox
        outbox = Task {
            await previous?.value
            await work()
        }
    }

    /// Waits until everything queued so far has been sent. For tests.
    package func flush() async {
        // Incoming work queues replies, and replies can finish an approval that queues an edit, so go round twice.
        for _ in 0..<3 {
            await inbox?.value
            await outbox?.value
            let answers = callbackAnswers
            callbackAnswers = []
            for task in answers { await task.value }
        }
    }
}
