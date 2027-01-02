import Foundation
import IronPetKit
import Observation
import os
import UIKit

/// Debug-level timestamps for each hop on the phone, to pair with the Mac's `mac.*` lines. A line has the hop name and a wall-clock time
/// in milliseconds, never message content.
enum PhoneHopLog {
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "send-latency")

    /// Called with each hop name. Tests read it; nothing sets it in the app.
    nonisolated(unsafe) static var tap: ((String) -> Void)?

    static func mark(_ hop: String) {
        tap?(hop)
        logger.debug("hop=\(hop, privacy: .public) t=\(Int(Date().timeIntervalSince1970 * 1000), privacy: .public)")
    }
}

/// A message the user sent that the Mac has not shown back yet. The transcript draws it at once, so the send does not wait for the network.
struct OutgoingMessage: Identifiable, Equatable {
    enum State: Equatable {
        /// The phone cannot reach the Mac. The message is saved on the phone and goes out, in order, when the connection is back.
        case waiting
        /// The upload or the send is in flight.
        case sending
        /// The Mac took it and the transcript has not shown it yet.
        case sent
        /// The send failed or the Mac did not answer in time. `retry` sends it again.
        case failed(String)
    }

    /// Draws as the transcript item `pending-<id>`.
    let id: UUID
    var text: String
    let date: Date
    var state: State
    /// The ids of the user messages the phone already had when this was sent. A new `ios` message with the same text that is not in this
    /// set is the Mac's copy of this one.
    var known: Set<String>
    var uploadIDs: [String] = []
    var reply: RemoteReplyRef?
    /// Text that was in the composer when a voice message was sent. The transcript follows it after a blank line.
    var typedText = ""
    /// The message the reply quotes, kept so a recording with no speech can put the quote back. Not saved: after a relaunch the
    /// transcript looks the message up by id.
    var quotedItem: RemoteChatItem?
    /// A message dictated and sent at once. Its text is empty until the Mac sends the transcript back.
    var isVoice = false
    /// Sent in voice mode: the Mac tells the agent to keep its reply brief and reads the reply to the phone as it streams in.
    var spoken = false
    /// The text was dictated, in the composer or as a voice message, even if the user edited it after. The agent is told so.
    var voiceInput = false
    /// Photos and files that upload when the message is sent. They stay on the message until it is delivered, so a waiting message can
    /// be sent after a relaunch.
    var files: [StagedFile] = []
    /// The recording of a voice message that could not be sent live, as 16 kHz mono 16-bit PCM. Dropped once the text is known.
    var audio: Data?
    /// A voice message the phone turns into text first and then sends itself, with the client id. Set when it carries attachments or
    /// was recorded offline. The Mac never claims its text, so no pushed item can settle it by mistake.
    var local = false
    /// When the message first started waiting for the connection. The age limit counts from here. Retry clears it.
    var queuedAt: Date?
    /// Loaded from the saved outbox after a launch. The transcript cannot hold its copy, since the phone does not know whether an
    /// earlier launch sent it, so it never settles against an item until it is sent again.
    var restored = false

    var isWaiting: Bool { state == .waiting }

    /// A voice message whose text the Mac has not sent yet.
    var isTranscribing: Bool { isVoice && text.isEmpty }

    /// The text of the message once the transcript is known: the typed text, a blank line, then the transcript.
    func withTranscript(_ transcript: String) -> String { typedText.isEmpty ? transcript : typedText + "\n\n" + transcript }

    /// A message of photos or files with no text. The Mac's copy has no text to match, so a full read settles it.
    var isAttachmentOnly: Bool { !isVoice && text.isEmpty && !files.isEmpty }

    var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    var itemID: String { Self.itemID(id) }
    static func itemID(_ id: UUID) -> String { "pending-\(id.uuidString)" }
    static func isPending(_ itemID: String) -> Bool { itemID.hasPrefix("pending-") }

    var item: RemoteChatItem { RemoteChatItem(id: itemID, kind: "user", date: date, origin: "ios", text: isTranscribing ? (isFailed ? "Voice message" : (isWaiting ? WaitingToTranscribe.text : "Transcribing…")) : (isAttachmentOnly ? (files.allSatisfy(\.isImage) ? "Photo" : "Attachment") : text)) }
}

/// Plain wording for a failed request. URLSession's own text ("The request timed out.", "The network connection was lost.") never reaches the chat.
enum PlainError {
    static let unreachable = "Can't reach your Mac."

    static func message(for error: Error) -> String {
        if let client = error as? ClientError {
            switch client {
            case .transport, .timedOut: return unreachable
            default: return client.errorDescription ?? unreachable
            }
        }
        if error is URLError { return unreachable }
        if let known = error as? SendTimedOut { return known.errorDescription ?? unreachable }
        return "Something went wrong. Try again."
    }
}

private struct SendTimedOut: LocalizedError {
    var errorDescription: String? { "The Mac did not answer in time." }
}

/// A photo or file of a message that has left the composer. Its bytes stay on the phone until the Mac has the message.
struct StagedFile: Equatable {
    var fileName: String
    var contentType: String
    var data: Data
    var isImage: Bool
}

/// What the Mac made of a saved recording.
enum SavedTranscript: Equatable {
    case text(String)
    /// The Mac heard no speech.
    case empty
    /// The phone could not reach the Mac. The recording keeps waiting.
    case unreachable
    case failed(String)
}

/// A photo, file or pasted image for the next message. It uploads when the message is sent.
struct PendingAttachment: Identifiable, Equatable {
    let id = UUID()
    var fileName: String
    var contentType: String
    var data: Data
    var isImage: Bool
    /// A small picture for the composer, set for pasted images. It lives in memory only.
    var preview: UIImage?

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// The Chat tab: the one chat the Mac has open. It reads `/v1/chat/current`, reads a message again when `chat.item` names it, and
/// reloads everything on connect, resync and any `chat.state`.
@MainActor @Observable
final class ChatModel: SocketModel {
    /// The agent whose chat this is. Nil is agent 1, the chat of a Mac that has no agent list, and its calls carry no `agentId`.
    @ObservationIgnored let agentId: String?
    /// The session this chat sends into by id (sync step 4d), for a phone that chats in a session of a reachable Mac. Nil is
    /// the chat the Mac has open. With a session, the chat shows the Mac's open chat while it is this session, and the
    /// saved session otherwise; a message goes to `POST /v1/chat/threads/:id/messages`, which opens the session on the Mac.
    @ObservationIgnored let sessionID: String?
    /// The device that runs the session, for the chat menu's header (mockup 02). Nil in the chat the Mac has open.
    var sessionDevice: RemoteDeviceLabel?
    /// Says where a tool row ran when it was not on the device that runs the session. Nil in the chat the Mac has open.
    var ranOnLabels: RanOnLabels?
    /// True while the Mac's open chat is this session, so its events and its running turn belong to this chat.
    private(set) var sessionOpen = false
    /// How long a message into a busy session waits before it goes again (decision 1 of sync step 4).
    @ObservationIgnored var sessionRetryInterval: Duration = .seconds(2)
    @ObservationIgnored private var busyRetry: Task<Void, Never>?

    init(client: IronPetClient, events: any EventSignalSource, network: NetworkHealth? = nil, agentId: String? = nil, session: String? = nil,
         onUnauthorized: @escaping () -> Void) {
        self.agentId = agentId.flatMap { $0.isEmpty || $0 == defaultAgentID ? nil : $0 }
        sessionID = session
        super.init(client: client, events: events, network: network, onUnauthorized: onUnauthorized)
    }

    /// False for a chat whose agent cannot read attachments. The composer then has no attach button, and nothing is attached by pasting
    /// or sharing either.
    var canAttach = true
    /// False for a chat whose agent reads photos only. The attach menu then has no File item, and a
    /// file that is not an image is refused.
    var canAttachFiles = true
    /// False for a chat with no options to change (project, agent, model, mode). The menu then has no
    /// Chat settings item.
    var hasSettings = true

    static let maxUploadBytes = 20 << 20
    /// Pending images at once, as many as the photo picker allows in one go.
    static let maxPendingImages = 4

    private(set) var snapshot: RemoteChatSnapshot?
    private(set) var items: [RemoteChatItem] = []
    /// The newest messages a read asks for, and the page before the oldest one shown.
    static let pageSize = 50
    /// Whether messages exist before `items`. Older pages load when the top of the transcript shows.
    private(set) var hasOlderHistory = false
    @ObservationIgnored private(set) var loadingOlder = false
    @ObservationIgnored private var lastRead: ContinuousClock.Instant?
    /// The ETag of the page the Mac last answered and the phone holds as it is. Nil once a message changed on the phone, so the next read asks in full.
    @ObservationIgnored private var etag: String?
    /// The event the shown messages are current to, as the Mac numbered it. The next read sends it and gets only what changed since.
    @ObservationIgnored private var cursor: (epoch: String, seq: Int)?
    /// How many reads took only changed messages. Tests read it.
    @ObservationIgnored private(set) var deltaReads = 0
    /// Counts the messages an event or a single read put on screen. A read of the newest page compares it with the value it started at.
    @ObservationIgnored private var changeStamp = 0
    /// The messages put on screen since a read of the newest page started, with the stamp each got. A read built from the Mac's chat
    /// as it was when the request arrived, so it can lack a message that an event brought in the meantime. Kept only while a read is in flight.
    @ObservationIgnored private var appliedDuringRead: [(stamp: Int, item: RemoteChatItem)] = []
    @ObservationIgnored private var readsInFlight = 0
    /// Numbers the reads of the newest page in the order they started, and the number of the newest one that was taken. An answer
    /// from an earlier request that arrives after a later one was taken is older than what is shown, so it is dropped.
    @ObservationIgnored private var readTicket = 0
    @ObservationIgnored private var takenTicket = 0
    @ObservationIgnored private var cache: (any ChatCaching)?
    var draft = "" {
        didSet { if draft.isEmpty { draftHasVoice = false } }
    }
    /// Dictation went into the draft. It stays set while the draft has text, so a dictated draft the user edits still counts as spoken.
    var draftHasVoice = false
    var attachments: [PendingAttachment] = []
    /// The message the next one answers.
    var replyTo: RemoteChatItem? {
        didSet { if replyTo == nil || replyTo?.id != oldValue?.id { replySelection = nil } }
    }
    /// The part of `replyTo` the reader selected and chose Ask about this for. Nil when the whole message is quoted.
    var replySelection: String?
    private(set) var sending = false

    /// Starts a reply to `item`, quoting only `selection` when the reader selected part of it. Blank text counts as no selection.
    func reply(to item: RemoteChatItem, selection: String? = nil) {
        let trimmed = selection?.trimmingCharacters(in: .whitespacesAndNewlines)
        replyTo = item
        replySelection = trimmed?.isEmpty == false ? trimmed : nil
    }
    /// Messages sent from this phone that the transcript has not caught up with. They show at the end of `displayItems`.
    private(set) var outbox: [OutgoingMessage] = []
    /// The event socket, set by the app. Typed messages go over it while it is open. Nil in tests that use HTTPS only.
    @ObservationIgnored var socket: (any ChatSocket)?
    /// A message that waits longer than this for the connection is not sent on its own any more. It shows Retry instead.
    static let maxWaitingAge: TimeInterval = 24 * 60 * 60
    /// The most messages the phone keeps waiting. The Mac remembers the last 512 client ids per device, so this stays well inside
    /// the window in which a resend is still recognized.
    static let outboxCapacity = 100
    /// Where waiting messages are saved. Set with `useOutbox`.
    @ObservationIgnored private var outboxStore: (any OutboxStoring)?
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored private var flushing = false
    /// The names of the files already written to the outbox store, so a save does not write them again.
    @ObservationIgnored private var savedFiles: Set<String> = []
    /// How long the Mac has to answer a send before the message is marked failed.
    @ObservationIgnored var sendTimeout: Duration = .seconds(15)
    /// The Mac's reason for refusing to open a thread or start a chat, shown as an alert.
    var conflictMessage: String?
    /// True while a saved thread is open on top of the thread list, so only that screen presents `conflictMessage`.
    var readerOpen = false
    private(set) var threads: [RemoteChatThread] = []
    /// Photos this phone sent, by the name the Mac saved them under, so the transcript shows a thumbnail instead of a chip.
    private(set) var sentPhotos: [String: Data] = [:]
    @ObservationIgnored private var pastedCount = 0
    @ObservationIgnored private var pickedCount = 0
    /// Why the last upload failed, while the composer holds the attachments again. The composer shows it with a Retry.
    private(set) var uploadFailure: String?
    /// The VoiceOver label of the Retry badge on the attachments, which shows only after an upload failed.
    var uploadRetryLabel: String? { uploadFailure.map { "Retry upload. \($0)" } }
    /// Screenshots and attached images the Mac holds, fetched by the id of their message.
    @ObservationIgnored lazy var images = sessionID.map { ChatImages(client: client, session: $0) } ?? ChatImages(client: client, agentId: agentId)

    var approvals: [RemoteApproval] { snapshot?.approvals ?? [] }
    /// The Mac's questions with the answers this phone chose and the Mac has not confirmed yet laid over them.
    var forms: [RemoteForm] {
        (snapshot?.forms ?? []).map { form in
            guard let chosen = pendingAnswers[form.id] else { return form }
            var shown = form
            shown.answers.merge(chosen) { _, mine in mine }
            return shown
        }
    }
    /// Answers chosen on the phone and not yet confirmed by the Mac, by form id and field id. They draw at once and go when the Mac's
    /// own copy arrives, or roll back when the Mac refuses.
    private(set) var pendingAnswers: [String: [String: RemoteFormAnswer]] = [:]
    /// Forms whose Submit or Skip is on its way to the Mac. The card shows them as pending and ignores a second tap.
    private(set) var submittingForms: Set<String> = []
    var queue: [RemoteQueued] { snapshot?.queue ?? [] }
    /// The Mac's background work list, as the Mac last sent it.
    var background: [RemoteBackgroundItem] { snapshot?.background ?? [] }
    /// Failed rows the user has opened the sheet on. The capsule stops showing them as new.
    private(set) var seenFailures: Set<String> = []
    var capsule: BackgroundCapsule { .make(states: background.map { ($0.id, $0.state) }, seenFailures: seenFailures) }
    var running: Bool { snapshot?.running ?? false }
    /// The dots mean "working, no text coming in". They show while a run goes or a sent message waits, and hide while the newest
    /// item is reply text. A tool or command item after the text brings them back until the next text chunk arrives.
    var showsTyping: Bool {
        Self.showsTyping(running: running || awaitingReply, last: displayItems.last, hasApprovals: !approvals.isEmpty, hasForms: !forms.isEmpty)
    }

    static func showsTyping(running: Bool, last: RemoteChatItem?, hasApprovals: Bool, hasForms: Bool) -> Bool {
        guard running, !hasApprovals, !hasForms else { return false }
        if let last, last.kind == "assistant", last.text?.isEmpty == false { return false }
        return true
    }
    /// The reply still being written: the newest item while a run goes and it is assistant text. Its time and speaker button wait for the run to end.
    var streamingItemID: String? { Self.streamingItemID(running: running, last: displayItems.last) }

    static func streamingItemID(running: Bool, last: RemoteChatItem?) -> String? {
        guard running, let last, last.kind == "assistant" else { return nil }
        return last.id
    }
    var title: String { snapshot?.title ?? "Chat" }

    /// "Claude Code · demo-app · Working", for the header.
    var subtitle: String {
        guard let snapshot else { return "" }
        let state: String
        switch snapshot.state {
        case "running": state = snapshot.activity ?? "Working"
        case "failed": state = "Failed"
        case "done": state = "Done"
        default: state = "Idle"
        }
        return [snapshot.agent.name, snapshot.folderLabel, state].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The Mac's transcript with this phone's unconfirmed messages after it. A message the Mac has shown back replaces its local copy, so
    /// each one appears once whichever arrives first: the answer to the send or the pushed item.
    var displayItems: [RemoteChatItem] { items + unconfirmed().map(\.item) }

    /// True when the reader just sent a message: the last display item is new and still a local pending copy. The Mac's echo replaces the
    /// pending id with its own, so it is not new-and-pending, and a message from the Mac or an automation never is.
    static func readerSent(previousLastID: String?, last: RemoteChatItem?) -> Bool {
        guard let last else { return false }
        return last.id != previousLastID && OutgoingMessage.isPending(last.id)
    }

    /// True while a sent message waits for the Mac, so the transcript shows the typing row before the Mac says it is running.
    var awaitingReply: Bool { unconfirmed().contains { !$0.isFailed && !$0.isWaiting } }

    /// The outbox without the messages the transcript already has. Each Mac item settles one local message, oldest first, so two
    /// identical texts sent in a row stay two messages until both arrive.
    /// A voice message with no text yet takes any new `ios` item, but only after the messages with text took theirs.
    private func unconfirmed() -> [OutgoingMessage] {
        var claimed = Set<String>()
        var settled = Set<UUID>()
        for transcribing in [false, true] {
            // A waiting message never reached the Mac, so no item in the transcript can be its copy.
            for message in outbox where message.isTranscribing == transcribing && !message.isWaiting && !message.restored && !message.isAttachmentOnly && !(transcribing && message.local) {
                guard let match = items.first(where: { $0.kind == "user" && $0.origin == "ios" && (transcribing || $0.text == message.text) && !message.known.contains($0.id) && !claimed.contains($0.id) }) else { continue }
                claimed.insert(match.id)
                settled.insert(message.id)
            }
        }
        return outbox.filter { !settled.contains($0.id) }
    }

    private var userItemIDs: Set<String> { Set(items.filter { $0.kind == "user" }.map(\.id)) }

    private func reconcile() {
        let keep = Set(unconfirmed().map(\.id))
        guard keep.count != outbox.count else { return }
        outbox.removeAll { !keep.contains($0.id) }
        PhoneHopLog.mark("phone.confirmed")
    }

    /// True while voice mode runs, so a message the phone sends itself is read aloud like any other voice mode message.
    var isVoiceMode: () -> Bool = { false }
    /// True when the composer holds text, attachments or a reply quote. A voice message sent at once carries them.
    var hasComposerContent: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || replyTo != nil }

    var canSend: Bool { !sending && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }

    override func reload() async { await fetch() }

    /// Loads the page of messages before the oldest one shown. The transcript calls it when its top comes into view, so a long chat
    /// reads a page at a time. A failure leaves the top as it was; the next time the top shows, it tries again.
    func loadOlder() async {
        guard hasOlderHistory, !loadingOlder, let oldest = items.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        let older: (items: [RemoteChatItem], hasMore: Bool?)
        if let sessionID, !sessionOpen {
            // A saved session is not the Mac's open chat, so its older pages come from the thread route.
            guard let page = await read(retriesTimeouts: false, { try await self.client.chatThread(id: sessionID, limit: Self.pageSize, before: oldest, agentId: self.agentId) }) else { return }
            older = (page.items, page.hasMore)
        } else {
            guard let page = await read(retriesTimeouts: false, { try await self.client.chat(limit: Self.pageSize, before: oldest, agentId: self.agentId) }) else { return }
            older = (page.items, page.hasMore)
        }
        let shown = Set(items.map(\.id))
        items = older.items.filter { !shown.contains($0.id) } + items
        hasOlderHistory = older.hasMore ?? false
    }

    /// The Mac's count of `query` over the whole chat, or over the saved session on screen, from its store. Nil when the Mac has no such
    /// route (an older Mac) or cannot be reached: find then searches the messages the phone holds.
    func findInWholeChat(_ query: String) async -> [RemoteChatFind.Match]? {
        let thread = sessionOpen ? nil : sessionID
        return await read(retriesTimeouts: false, { try await self.client.chatFind(query: query, thread: thread, agentId: self.agentId) })
    }

    /// Loads the messages from a few above `itemID` up to the oldest one shown, so a jump to an old match has its row. True when the
    /// message is shown afterwards.
    @discardableResult
    func loadThrough(_ itemID: String) async -> Bool {
        // A page the reader's scroll started is allowed to finish, so a step to a match is not dropped while it runs.
        var waits = 0
        while loadingOlder, waits < 100 { waits += 1; try? await Task.sleep(for: .milliseconds(50)) }
        if items.contains(where: { $0.id == itemID }) { return true }
        guard !loadingOlder, let oldest = items.first?.id else { return false }
        loadingOlder = true
        defer { loadingOlder = false }
        let thread = sessionOpen ? nil : sessionID
        guard let page = await read(retriesTimeouts: false, { try await self.client.chatAround(through: itemID, before: oldest, thread: thread, agentId: self.agentId) }) else { return false }
        let shown = Set(items.map(\.id))
        items = page.items.filter { !shown.contains($0.id) } + items
        hasOlderHistory = page.hasMore
        return items.contains { $0.id == itemID }
    }

    /// A reload after a burst of `chat.state` events. It waits until the events stop, so a turn that changes the state many times reads
    /// the chat once.
    private func scheduleReload() {
        debouncer.run("chat") { [weak self] in await self?.reload() }
    }

    /// Reads the newest page of chat, and keeps the older pages already loaded before it. Returns false when the read failed. The shared
    /// client retries and reports, so a failure here only leaves the transcript as it was.
    @discardableResult
    private func fetch() async -> Bool {
        if let sessionID { return await fetchSession(sessionID) }
        readTicket += 1
        let ticket = readTicket, startedAt = changeStamp
        readsInFlight += 1
        defer {
            readsInFlight -= 1
            if readsInFlight == 0 { appliedDuringRead = [] }
        }
        guard let result = await read(retriesTimeouts: false, { try await self.client.chatIfChanged(etag: self.etag, limit: Self.pageSize, after: self.cursor?.seq, epoch: self.cursor?.epoch, agentId: self.agentId) }) else { return false }
        // The answer to an earlier request came after the answer to a later one: it shows the chat as it was before.
        guard ticket > takenTicket else { return true }
        // A 304 means the Mac's chat is still the page saved with this ETag: what is shown already is current.
        switch result {
        case .notModified: break
        case .snapshot(let fresh, let newETag):
            let bridge = await messagesBetweenLoadedAndNewest(fresh)
            // The read of the gap took time, and a newer answer may have been taken meanwhile.
            guard ticket > takenTicket else { return true }
            takenTicket = ticket
            adopt(fresh, etag: newETag, bridge: bridge)
            keepMessagesFromEvents(since: startedAt)
        }
        lastRead = ContinuousClock.now
        errorMessage = nil
        // A sent message of attachments only has no text to match. The full read holds the Mac's copy.
        outbox.removeAll { $0.isAttachmentOnly && $0.state == .sent }
        reconcile()
        return true
    }

    /// The chat of a session by id. While the Mac's open chat is the session, its newest page is read as for the Mac's open chat, so a reply
    /// streams in. Otherwise the saved session shows, read from the Mac, with no running turn, approvals or questions of another chat.
    private func fetchSession(_ id: String) async -> Bool {
        guard let result = await read(retriesTimeouts: false, { try await self.client.chatIfChanged(etag: self.etag, limit: Self.pageSize, agentId: self.agentId) })
        else { return false }
        if case .snapshot(let fresh, let newETag) = result {
            if fresh.threadID == id {
                dropSyncedCopy()
                sessionOpen = true
                cursor = nil
                var page = fresh
                page.delta = nil
                // The pages loaded from the thread route stay: the same message has the same id on both routes.
                let bridge = await messagesBetweenLoadedAndNewest(page)
                adopt(page, etag: newETag, bridge: bridge)
                cursor = nil
            } else {
                sessionOpen = false
                guard let saved = await read({ try await self.client.chatThread(id: id, limit: Self.pageSize, agentId: self.agentId) }) else { return false }
                dropSyncedCopy()
                var page = fresh
                page.threadID = id
                page.title = saved.thread.title
                page.folderLabel = saved.thread.folderLabel
                // The open chat's agent may be another one; the subtitle names the session's.
                if !saved.thread.agent.isEmpty, saved.thread.agent != fresh.agent.id {
                    let name = fresh.options.agents.first { $0.id == saved.thread.agent }?.name ?? saved.thread.agent
                    page.agent = RemoteChatAgent(id: saved.thread.agent, name: name)
                }
                page.state = "idle"
                page.running = false
                page.activity = nil
                page.runStarted = nil
                page.notice = nil
                page.approvals = []
                page.forms = []
                page.queue = []
                page.background = []
                // A reload of the session already shown keeps the older pages the user scrolled up to, and puts the newest page after them.
                var merged = saved.items
                var older = saved.hasMore ?? false
                if snapshot?.threadID == id, let first = saved.items.first, let at = items.firstIndex(where: { $0.id == first.id }), at > 0 {
                    merged = Array(items[..<at]) + saved.items
                    older = hasOlderHistory
                }
                page.items = merged
                // A Mac that ignores `limit` sent the whole thread and no `has_more`, so there is nothing older to ask for.
                page.hasMore = older
                page.epoch = nil
                page.seq = nil
                page.delta = nil
                snapshot = page
                items = merged
                hasOlderHistory = older
                fullReads += 1
                etag = newETag
            }
        }
        lastRead = ContinuousClock.now
        errorMessage = nil
        outbox.removeAll { $0.isAttachmentOnly && $0.state == .sent }
        reconcile()
        return true
    }

    /// After a read of the newest page, puts back the messages an event brought in while the read was in flight, if the page lacks them,
    /// so a turn the Mac started does not vanish from the end of the transcript. The page may also hold older text of the others, so
    /// one more read follows, and the next one asks in full.
    private func keepMessagesFromEvents(since stamp: Int) {
        guard changeStamp != stamp else { return }
        var latest: [String: RemoteChatItem] = [:]
        for entry in appliedDuringRead where entry.stamp > stamp { latest[entry.item.id] = entry.item }
        let shown = Set(items.map(\.id))
        for entry in appliedDuringRead where entry.stamp > stamp && !shown.contains(entry.item.id) {
            guard let item = latest.removeValue(forKey: entry.item.id) else { continue }
            items.insert(item, at: Self.position(of: item, in: items))
        }
        etag = nil
        scheduleReload()
    }

    /// Takes the newest page the Mac answered. It replaces the newest messages, keeps the older pages already loaded, and is saved with
    /// its ETag for the next launch.
    /// `bridge` holds the messages between the loaded pages and the newest page, starting with a message that is already loaded.
    private func adopt(_ fresh: RemoteChatSnapshot, etag newETag: String?, bridge: [RemoteChatItem] = []) {
        if fresh.delta == true { return adoptDelta(fresh, etag: newETag) }
        snapshot = fresh
        if let epoch = fresh.epoch, let seq = fresh.seq { cursor = (epoch, seq) } else { cursor = nil }
        // The messages before the page's first one stay, since they were loaded on scroll. Only a read with none loaded takes `hasMore`.
        // A bridge that no longer starts at a loaded message (the chat changed during the read) is left out, so the newest page replaces the messages after the overlap.
        let page = bridge.first.flatMap { first in items.contains { $0.id == first.id } } == true ? bridge + fresh.items : fresh.items
        let older = page.first.flatMap { first in items.firstIndex { $0.id == first.id } } ?? 0
        items = Array(items.prefix(older)) + page
        if older == 0 { hasOlderHistory = fresh.hasMore ?? false }
        fullReads += 1
        etag = newETag
        cache?.save(SavedChat(etag: newETag, snapshot: Self.savable(fresh), hasOlderHistory: fresh.hasMore ?? false))
    }

    /// The messages that lie between the pages loaded so far and the newest page, when the newest page shares no message with them. A
    /// chat that moved on by more than a page while the reader was away, or a session that the Mac opened, gives such a page. Without
    /// these messages the loaded pages would be dropped, and the reader's place with them. Empty when there is no gap, or when the Mac
    /// cannot say (an older Mac answers 404), and the page then replaces the messages after the overlap. The first message is one
    /// that is already loaded, so `adopt` finds where the pages join.
    private func messagesBetweenLoadedAndNewest(_ fresh: RemoteChatSnapshot) async -> [RemoteChatItem] {
        guard fresh.delta != true, let last = items.last?.id, let first = fresh.items.first?.id else { return [] }
        let loaded = Set(items.map(\.id))
        guard !fresh.items.contains(where: { loaded.contains($0.id) }) else { return [] }
        guard let page = await read(retriesTimeouts: false, { try await self.client.chatAround(through: last, before: first, thread: nil, agentId: self.agentId) }) else { return [] }
        let newest = Set(fresh.items.map(\.id))
        let gap = page.items.filter { !newest.contains($0.id) }
        // Without a loaded message at its start, the gap does not join the pages.
        guard let head = gap.first, loaded.contains(head.id) else { return [] }
        return gap
    }

    /// Takes the messages that changed after the cursor: a known id is replaced where it is, a new one goes at the end. The rest of the
    /// thread stays as it is, so a reconnect costs the few messages that changed and not a page.
    private func adoptDelta(_ fresh: RemoteChatSnapshot, etag newETag: String?) {
        var merged = items
        for item in fresh.items {
            if let index = merged.firstIndex(where: { $0.id == item.id }) { merged[index] = item } else { merged.insert(item, at: Self.position(of: item, in: merged)) }
        }
        items = merged
        var page = fresh
        page.items = Array(merged.suffix(Self.pageSize))
        snapshot = page
        if let epoch = fresh.epoch, let seq = fresh.seq { cursor = (epoch, seq) }
        deltaReads += 1
        etag = newETag
        cache?.save(SavedChat(etag: newETag, snapshot: Self.savable(page), hasOlderHistory: hasOlderHistory))
    }

    /// The part of a page worth keeping on disk: the messages and the chat's name and agent. Approvals, forms, the queue and a running
    /// turn are the live Mac's, so a saved page never offers them.
    static func savable(_ page: RemoteChatSnapshot) -> RemoteChatSnapshot {
        var saved = page
        saved.approvals = []
        saved.forms = []
        saved.queue = []
        saved.running = false
        saved.activity = nil
        saved.runStarted = nil
        return saved
    }

    /// A chat that shows messages kept on the phone (the saved page, or the synced copy of a session) is not a chat that never loaded, so the
    /// full-page error stays away and the strip says the Mac is not reachable.
    override var showsLoadError: Bool { super.showsLoadError && items.isEmpty }

    /// True while the messages on screen are the synced copy of a session, put there by `showSyncedCopy`, and no read has replaced them.
    @ObservationIgnored private var showsSyncedCopy = false

    /// Clears the synced copy once the Mac's page is about to replace it. A read that fails halfway keeps the copy on screen.
    private func dropSyncedCopy() {
        guard showsSyncedCopy else { return }
        items = []
        showsSyncedCopy = false
    }

    /// Shows the phone's synced copy of a session, so opening it with the Mac away shows the messages saved last time. The first read
    /// that works replaces them with the Mac's page. Only a chat with nothing shown takes it, and only text lines: an image or a tool
    /// line stays on the Mac until it answers.
    func showSyncedCopy(_ messages: [StoredChatMessage]) {
        guard snapshot == nil, items.isEmpty else { return }
        items = messages.filter { $0.image == nil && ($0.role == .user || $0.role == .assistant) }
            .map { RemoteChatItem(id: $0.id, kind: $0.role.rawValue, text: $0.text) }
        showsSyncedCopy = !items.isEmpty
    }

    /// Shows the chat saved last time, at once, and saves each page the Mac answers from now on. Only a launch with nothing shown loads it.
    func useCache(_ cache: any ChatCaching) {
        self.cache = cache
        guard let saved = cache.load(), snapshot == nil, items.isEmpty else { return }
        snapshot = saved.snapshot
        items = saved.snapshot.items
        hasOlderHistory = saved.hasOlderHistory
        etag = saved.etag
        if let epoch = saved.snapshot.epoch, let seq = saved.snapshot.seq { cursor = (epoch, seq) }
    }

    override func handle(_ event: RemoteEvent) async {
        // Another agent's chat event says nothing about this chat. Agent 1's events carry no id, and a Mac that names agent 1 is read the same way.
        let eventAgent = event.agentId.flatMap { $0.isEmpty || $0 == defaultAgentID ? nil : $0 }
        if event.kind == RemoteEvent.chatItem || event.kind == RemoteEvent.chatState, eventAgent != agentId { return }
        switch event.kind {
        case RemoteEvent.chatItem:
            // A message of another chat the Mac has open, or the first of this session once the Mac opened it: a read tells which.
            if sessionID != nil, !sessionOpen { return scheduleReload() }
            guard let id = event.id else { return await reload() }
            // With older pages loaded, a message the phone does not hold may sit above the end, and the newest page places it. A message
            // the event carries that is not older than the last one shown is new and goes at the end, so a streaming reply grows on each
            // event instead of appearing whole after the debounce.
            if hasOlderHistory, !items.contains(where: { $0.id == id }), !Self.isNewest(event.item, after: items.last) { return scheduleReload() }
            if let item = event.item, item.id == id {
                // The Mac sent the message with the event: no read needed.
                PhoneHopLog.mark("phone.event")
                apply(item, from: .event)
            } else {
                // An older Mac, or a message too long to send along. The read runs on its own task so the next event is not held
                // up behind it.
                requestRefresh(id)
            }
        case RemoteEvent.chatState:
            scheduleReload()
        default: break
        }
    }

    private enum Source { case event, read }

    /// Bumped each time a message changes from an event or a full read. A read that started before the bump holds older text.
    @ObservationIgnored private var revisions: [String: Int] = [:]
    @ObservationIgnored private var fullReads = 0
    /// The messages with a read in flight, and those that changed again while it ran.
    @ObservationIgnored private var refreshing: Set<String> = []
    @ObservationIgnored private var stale: Set<String> = []

    /// True when the item came with its date and is not older than the last message the phone shows, so it belongs at the end.
    private static func isNewest(_ item: RemoteChatItem?, after last: RemoteChatItem?) -> Bool {
        guard let item, let date = item.date else { return false }
        guard let lastDate = last?.date else { return last == nil }
        return date >= lastDate
    }

    /// Where a new message goes: after every message the Mac created before it. Events can arrive out of order, so a reply whose event
    /// came first still ends up below the message it answers once that message arrives. Messages with an `order` compare by it, which
    /// separates two messages in the same second. Older ones compare by `date`. A message with neither goes at the end.
    static func position(of item: RemoteChatItem, in items: [RemoteChatItem]) -> Int {
        var index = items.count
        while index > 0, isLater(items[index - 1], than: item) { index -= 1 }
        return index
    }

    private static func isLater(_ a: RemoteChatItem, than b: RemoteChatItem) -> Bool {
        if let x = a.order, let y = b.order { return x > y }
        if let x = a.date, let y = b.date { return x > y }
        return false
    }

    private func apply(_ item: RemoteChatItem, from source: Source) {
        // The shown messages no longer match the saved page, so the saved ETag cannot vouch for them. The saved file stays as it was.
        etag = nil
        changeStamp += 1
        if readsInFlight > 0 { appliedDuringRead.append((changeStamp, item)) }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            if items[index] != item { items[index] = item }
        } else {
            items.insert(item, at: Self.position(of: item, in: items))
        }
        if source == .event { revisions[item.id, default: 0] += 1 }
        reconcile()
    }

    /// Reads one message again. At most one read per message runs at a time. An event that arrives meanwhile marks the message stale,
    /// and the read runs once more when the first ends, so the last state wins and a burst costs two reads, not one per event.
    private func requestRefresh(_ id: String) {
        guard refreshing.insert(id).inserted else {
            stale.insert(id)
            return
        }
        Task { [weak self] in
            while let self {
                self.stale.remove(id)
                await self.refreshItem(id)
                guard self.stale.contains(id) else { break }
            }
            self?.refreshing.remove(id)
        }
    }

    /// One streamed message: read it and replace it, or add it at the end. A message the Mac no longer has means the chat changed under us.
    private func refreshItem(_ id: String) async {
        let revision = revisions[id, default: 0], reads = fullReads
        guard let item = await read({ try await self.client.chatMessage(id: id, agentId: self.agentId) }) else {
            // A message the Mac no longer has means the chat changed under us.
            if case ClientError.api(404, _, _)? = lastError { await reload() }
            return
        }
        // An event or a full read that finished while this one was in flight holds newer text than this answer.
        guard revisions[id, default: 0] == revision, fullReads == reads else { return }
        apply(item, from: .read)
        PhoneHopLog.mark("phone.item")
    }

    // MARK: Widgets

    /// The Mac gets the texts of the widgets' fields one at a time, in the order they were typed.
    /// One queue per widget, so a field typed into one card is never sent under another card's message id.
    @ObservationIgnored private var widgetQueues: [String: DashboardValueQueue] = [:]
    func widgetValues(for id: String) -> DashboardValueQueue {
        if let queue = widgetQueues[id] { return queue }
        let queue = DashboardValueQueue()
        widgetQueues[id] = queue
        return queue
    }
    /// What the last click on a widget said went wrong, by message id, in the Mac's words. Shown as a caption under the card.
    private(set) var widgetNotices: [String: String] = [:]
    /// Opens a link a widget click asked for. The chat screen sets it to Safari.
    @ObservationIgnored var openWidgetLink: (URL) -> Void = { _ in }

    /// A click on the widget of message `item`: the Mac runs the handler and answers with the widget as it is now, which replaces the
    /// card. A prompt the widget sends is sent by the Mac, so the phone sends no message of its own. It shows when the chat updates.
    func widgetTap(item id: String, handler: String, value: String? = nil) async {
        widgetNotices[id] = nil
        guard let index = items.firstIndex(where: { $0.id == id }), let drawn = items[index].widget else { return }
        guard let thread = sessionID ?? snapshot?.threadID else { widgetNotices[id] = NeedsMac.message; return }
        guard let answer = await run({ try await self.client.chatWidgetClick(thread: thread, item: id, handler: handler, value: value, revision: drawn.revision) }) else {
            widgetNotices[id] = errorMessage ?? NeedsMac.message
            return
        }
        // A newer widget may have arrived while the click ran. The answer replaces the widget only when it is not older.
        if var current = items.first(where: { $0.id == id }), answer.widget.revision >= (current.widget?.revision ?? 0) {
            current.widget = answer.widget
            // Counts as an event, so a read of this message that started before the click cannot put the older widget back.
            apply(current, from: .event)
        }
        widgetNotices[id] = answer.problem
        for effect in answer.effects where effect.kind == "open" {
            if let text = effect.value, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()) { openWidgetLink(url) }
        }
    }

    /// The send of a queued field event. A password is not sent: the Mac's widget click has no field for a secret.
    func widgetTap(item id: String, event: DashboardValueEvent) async {
        guard !event.isSecret else {
            widgetNotices[id] = "A password cannot be sent from a chat widget."
            return
        }
        await widgetTap(item: id, handler: event.action, value: event.value)
    }

    // MARK: Composer

    func attach(data: Data, fileName: String, contentType: String) {
        guard canTake(fileName: fileName, contentType: contentType, size: data.count) else { return }
        attachments.append(PendingAttachment(fileName: fileName, contentType: contentType, data: data, isImage: contentType.hasPrefix("image/")))
    }

    /// Files from the Files picker, in picked order. A file over the limit comes without its bytes and gets the same message.
    func attach(picked: [PickedFile]) {
        for file in picked {
            if file.oversize {
                _ = canTake(fileName: file.fileName, contentType: file.contentType, size: Self.maxUploadBytes + 1)
            } else if let data = file.data {
                attach(data: data, fileName: file.fileName, contentType: file.contentType)
            }
        }
    }

    private func canTake(fileName: String, contentType: String, size: Int) -> Bool {
        guard canAttach else { return false }
        guard canAttachFiles || contentType.hasPrefix("image/") else {
            errorMessage = "This chat takes photos only."
            return false
        }
        guard size <= Self.maxUploadBytes else {
            errorMessage = "\(fileName) is larger than 20 MB, which the Mac does not accept."
            return false
        }
        return true
    }

    /// A pasted image. It is converted to JPEG (PNG with transparency), shrunk to 2048 px and stripped of metadata off the main
    /// thread, then added with a thumbnail. Returns false when it was refused, with `errorMessage` saying why.
    @discardableResult
    func attachPastedImage(_ raw: Data) async -> Bool {
        guard canAttach else { return false }
        pastedCount += 1
        return await attachImage(raw, name: "pasted-image-\(pastedCount)")
    }

    /// Photos from the picker. Each loader returns the photo's bytes. A photo that cannot be loaded is reported, and the others still
    /// attach. The picker hands over HEIC and full-size originals, so they go through the same conversion as a pasted image.
    func attachPhotos(_ loaders: [@Sendable () async throws -> Data?]) async {
        guard canAttach else { return }
        var failed = 0
        for load in loaders {
            guard let raw = try? await load(), !raw.isEmpty else { failed += 1; continue }
            pickedCount += 1
            // The limit or an unreadable image sets its own message, which matters more than the load count.
            if await !attachImage(raw, name: "photo-\(pickedCount)") { return }
        }
        if failed > 0 {
            errorMessage = failed == 1 ? "A photo could not be loaded. Try picking it again." : "\(failed) photos could not be loaded. Try picking them again."
        }
    }

    /// A picture from the camera. It goes through `attachPhotos`, so it is converted, shrunk and counted like a library photo.
    func attachCapturedPhoto(_ image: UIImage) async {
        // The camera's own JPEG keeps the orientation as a tag, which `PastedImage` applies.
        let data = image.jpegData(compressionQuality: 1)
        await attachPhotos([{ data }])
    }

    private func attachImage(_ raw: Data, name: String) async -> Bool {
        guard attachments.filter(\.isImage).count < Self.maxPendingImages else {
            errorMessage = "You can attach up to \(Self.maxPendingImages) images to one message."
            return false
        }
        let image = await Task.detached(priority: .userInitiated) { PastedImage.normalize(data: raw) }.value
        guard let image else {
            errorMessage = "That image could not be read."
            return false
        }
        // The next one may have been added while this one was still converting.
        guard attachments.filter(\.isImage).count < Self.maxPendingImages else {
            errorMessage = "You can attach up to \(Self.maxPendingImages) images to one message."
            return false
        }
        var pending = PendingAttachment(fileName: "\(name).\(image.fileExtension)", contentType: image.contentType, data: image.data, isImage: true)
        pending.preview = PastedImage.thumbnail(from: image.data)
        attachments.append(pending)
        errorMessage = nil
        return true
    }

    func removeAttachment(_ attachment: PendingAttachment) {
        attachments.removeAll { $0 == attachment }
        if attachments.isEmpty { uploadFailure = nil }
    }

    /// Clears the composer and shows the message in the transcript at once, then uploads the attachments one by one and sends the message
    /// with their ids. When an upload fails nothing is sent, and the text, the attachments and the reply come back. When the send
    /// fails or the Mac does not answer in time, the message stays in the transcript marked failed, and `retry` sends it again.
    func send() async {
        guard canSend else { return }
        uploadFailure = nil
        sending = true
        defer { sending = false }
        PhoneHopLog.mark("phone.send")
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = draft, pending = attachments, quoted = replyTo, quotedSelection = replySelection
        let viaVoice = draftHasVoice
        draft = ""
        attachments = []
        replyTo = nil
        replySelection = nil
        func restore() {
            // Something typed while the send was running stays, after the text that came back.
            draft = draft.isEmpty ? original : original + "\n" + draft
            if viaVoice { draftHasVoice = true }
            attachments = pending + attachments
            if replyTo == nil { replyTo = quoted; replySelection = quotedSelection }
        }
        let quote = quoted.map { RemoteReplyRef(itemID: $0.id, selectionText: quotedSelection) }
        // Every message goes through the outbox, with its attachments, so one that cannot be sent now waits with its photos.
        var message = OutgoingMessage(id: UUID(), text: text, date: Date(), state: .sending, known: userItemIDs, reply: quote)
        message.files = pending.map { StagedFile(fileName: $0.fileName, contentType: $0.contentType, data: $0.data, isImage: $0.isImage) }
        message.voiceInput = viaVoice
        outbox.append(message)
        // A message the Mac or the connection refuses stays in the transcript with Retry, and its attachments stay with it.
        let result = await deliver(message.id, restoreOnUploadFailure: true)
        if case .uploadFailed(let reason) = result {
            outbox.removeAll { $0.id == message.id }
            // A sign-out leaves no reason, and then there is nothing to retry.
            // The composer shows the failure on the attachments, so no chat-level row repeats it.
            uploadFailure = reason.isEmpty ? nil : "The upload failed. \(reason)"
            return restore()
        }
        // A message of attachments only has no text to show or retry, so a send the Mac refused gives the composer its content back.
        if text.isEmpty, result == .failed || result == .refused {
            outbox.removeAll { $0.id == message.id }
            persistOutbox()
            restore()
        }
    }

    /// Sends `text` as its own message and leaves the composer, its attachments and its reply as they are. A failure shows on the message in the chat, with Retry.
    func sendPrompt(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let message = OutgoingMessage(id: UUID(), text: text, date: Date(), state: .sending, known: userItemIDs, reply: nil)
        outbox.append(message)
        await deliver(message.id)
    }

    /// Sends a failed message again. The state changes before the first await, so a second tap does nothing.
    func retry(_ id: UUID) async {
        guard let index = outbox.firstIndex(where: { $0.id == id }), outbox[index].isFailed else { return }
        outbox[index].state = .sending
        // A retry starts the waiting clock again, so a message the user retries is not failed for its old age at the next reconnect.
        outbox[index].queuedAt = nil
        outbox[index].restored = false
        // The Mac may have dropped the uploads since (it forgets them when it quits), so a manual retry uploads the files again.
        outbox[index].uploadIDs = []
        let message = outbox[index]
        // A voice message without text sends its audio again. One with text only needs the Mac to put it in the chat.
        if message.isTranscribing {
            if message.audio != nil { await sendSavedVoice(id) } else { await resendVoice(id.uuidString.lowercased()) }
            return
        }
        await deliver(id)
    }

    private enum Delivery: Equatable {
        case delivered
        /// The Mac answered that it will not take the message.
        case refused
        /// The phone could not reach the Mac, and the message now waits in the outbox.
        case offline
        /// An attachment could not be uploaded for a reason other than a missing connection. Only returned when the caller asked for it.
        case uploadFailed(String)
        /// Anything else: the Mac did not answer in time, the token is gone, or the outbox is full.
        case failed
    }

    /// Sends the message of the outbox with this id: uploads its attachments, then sends the text with their ids. A message the phone
    /// cannot send for lack of a connection waits, and `flushOutbox` sends it later.
    @discardableResult
    private func deliver(_ id: UUID, restoreOnUploadFailure: Bool = false) async -> Delivery {
        guard let first = outbox.first(where: { $0.id == id }) else { return .failed }
        func mark(_ state: OutgoingMessage.State) {
            if let index = outbox.firstIndex(where: { $0.id == id }) { outbox[index].state = state }
            persistOutbox()
        }
        // A message typed while an earlier one waits or is on its way from the outbox goes behind it, so the Mac sees them in order.
        if let index = outbox.firstIndex(where: { $0.id == id }), outbox[..<index].contains(where: { $0.queuedAt != nil && ($0.isWaiting || $0.state == .sending) }) {
            enqueue(id)
            kickFlush()
            return .offline
        }
        let client = self.client, timeout = sendTimeout
        let text = first.text, reply = first.reply, spoken = first.spoken, voiceInput = first.voiceInput
        var uploadIDs = first.uploadIDs
        var photos: [String: Data] = [:]
        if uploadIDs.isEmpty {
            for file in first.files {
                do {
                    let upload = try await client.upload(file.data, fileName: file.fileName, contentType: file.contentType)
                    uploadIDs.append(upload.id)
                    if file.isImage, let stored = upload.storedName { photos[stored] = file.data }
                } catch ClientError.unauthorized {
                    onUnauthorized()
                    if restoreOnUploadFailure { return .uploadFailed("") }
                    mark(.failed("Sign in again to send."))
                    return .failed
                } catch is CancellationError {
                    mark(.failed("The send was cancelled."))
                    return .failed
                } catch where Self.isUnreachable(error) {
                    enqueue(id)
                    return outbox.contains { $0.id == id && $0.isWaiting } ? .offline : .failed
                } catch {
                    if restoreOnUploadFailure { return .uploadFailed(PlainError.message(for: error)) }
                    mark(.failed("The upload failed. \(PlainError.message(for: error))"))
                    return .failed
                }
            }
            if let index = outbox.firstIndex(where: { $0.id == id }) { outbox[index].uploadIDs = uploadIDs }
        }
        // The user may have deleted the message while its attachments uploaded.
        guard outbox.contains(where: { $0.id == id }) else { return .failed }
        // The id is the message's own, so a Retry sends the same id and the Mac creates the message once.
        let clientID = id.uuidString.lowercased()
        do {
            try await Self.withTimeout(timeout) { [socket, agentId, sessionID] in
                // A session by id goes over HTTPS, which opens it on the Mac first (sync step 4b's route).
                if let sessionID {
                    PhoneHopLog.mark("phone.post")
                    _ = try await client.sendMessage(threadID: sessionID, text: text, uploadIDs: uploadIDs, reply: reply, clientID: clientID, spoken: spoken, voiceInput: voiceInput)
                    PhoneHopLog.mark("phone.ack")
                    return
                }
                // The open event socket carries messages without attachments. Without it, or when the Mac did not announce `chat.send`,
                // the send goes over HTTPS as before.
                // The socket frame has no agent field, so only agent 1 sends over it.
                if uploadIDs.isEmpty, agentId == nil, let socket, socket.canSendChat {
                    PhoneHopLog.mark("phone.socket")
                    do {
                        _ = try await socket.sendChat(clientID: clientID, text: text, reply: reply, spoken: spoken, voiceInput: voiceInput)
                        PhoneHopLog.mark("phone.socket.ack")
                        return
                    } catch SocketSendError.unavailable {
                    } catch SocketSendError.closed {
                        // The socket closed after the frame left. The Mac may have taken it, and the same id makes the HTTPS send safe.
                    }
                }
                PhoneHopLog.mark("phone.post")
                _ = try await client.sendMessage(text: text, uploadIDs: uploadIDs, reply: reply, clientID: clientID, agentId: agentId, spoken: spoken, voiceInput: voiceInput)
                PhoneHopLog.mark("phone.ack")
            }
            errorMessage = nil
        } catch ClientError.api(409, _, _) where sessionID != nil {
            // A turn runs or a question waits on the Mac (decision 1 of sync step 4). The message waits and goes again on its own. The
            // Mac keeps the uploads until a message uses them, so the retry sends the same ids instead of uploading the files again.
            // The photos uploaded now are the ones the retry sends, so the transcript shows them from here.
            sentPhotos.merge(photos) { _, new in new }
            enqueue(id)
            retryWhenIdle()
            return outbox.contains { $0.id == id && $0.isWaiting } ? .offline : .failed
        } catch SocketSendError.refused(_, let message) {
            mark(.failed(message))
            return .refused
        } catch ClientError.unauthorized {
            mark(.failed("Sign in again to send."))
            onUnauthorized()
            return .failed
        } catch is CancellationError {
            mark(.failed("The send was cancelled."))
            return .failed
        } catch where Self.isUnreachable(error) {
            // The Mac is out of reach (no network, asleep, relay down). Keep the message and send it on the next connect. The
            // attachments upload again then, since the Mac may not have kept these.
            if let index = outbox.firstIndex(where: { $0.id == id }) { outbox[index].uploadIDs = [] }
            enqueue(id)
            return outbox.contains { $0.id == id && $0.isWaiting } ? .offline : .failed
        } catch {
            // The failed row under the message carries the reason and its Retry. No banner repeats it.
            mark(.failed(PlainError.message(for: error)))
            return .failed
        }
        sentPhotos.merge(photos) { _, new in new }
        mark(.sent)
        // Once the whole chat is read the Mac's copy is in `items`, or the message is in its queue, so the local copy is done.
        if await fetch() { outbox.removeAll { $0.id == id } }
        persistOutbox()
        return .delivered
    }

    /// True when the Mac could not be reached. The relay answers 502, 503 or 504 when it cannot reach the Mac (tunnel down, Mac asleep).
    /// Any other status came from the Mac itself, so the message fails with Retry.
    static func isUnreachable(_ error: Error) -> Bool {
        switch error {
        case ClientError.transport: return true
        case ClientError.api(let status, _, _): return [502, 503, 504].contains(status)
        default: return error is URLError
        }
    }

    // MARK: Outbox

    /// Loads the saved outbox and keeps saving it from now on. Call it once, before `start()`. A message that was waiting or on its
    /// way when the app ended comes back as waiting: a resend carries the same client id, so the Mac still makes it once.
    func useOutbox(_ store: any OutboxStoring) {
        outboxStore = store
        let restored = store.load().filter { record in !outbox.contains { $0.id == record.id } }
        for record in restored.prefix(Self.outboxCapacity) {
            var message = OutgoingMessage(id: record.id, text: record.text, date: record.date, state: record.failure.map { .failed($0) } ?? .waiting, known: [], reply: record.reply)
            message.isVoice = record.isVoice ?? false
            message.voiceInput = record.voiceInput ?? message.isVoice
            message.typedText = record.typedText ?? ""
            message.local = message.isVoice
            message.audio = record.audioName.flatMap { store.readFile(name: $0) }
            message.files = (record.files ?? []).compactMap { ref in
                store.readFile(name: ref.name).map { StagedFile(fileName: ref.fileName, contentType: ref.contentType, data: $0, isImage: ref.isImage) }
            }
            // A recording or photo whose file is gone cannot be sent. The text, if any, still can.
            if message.isVoice, message.text.isEmpty, message.audio == nil { continue }
            if !message.isVoice, message.text.isEmpty, message.files.isEmpty { continue }
            message.queuedAt = record.queuedAt
            message.restored = true
            outbox.append(message)
        }
        outbox.sort { $0.date < $1.date }
    }

    func persistOutbox() {
        guard let outboxStore else { return }
        let records: [OutboxRecord] = outbox.compactMap { message in
            guard let queuedAt = message.queuedAt else { return nil }
            var failure: String?
            switch message.state {
            case .waiting, .sending: break
            case .failed(let reason): failure = reason
            case .sent: return nil
            }
            var record = OutboxRecord(id: message.id, text: message.text, date: message.date, queuedAt: queuedAt, replyItemID: message.reply?.itemID, replySelection: message.reply?.selectionText, failure: failure)
            if message.isVoice { record.isVoice = true }
            if message.voiceInput { record.voiceInput = true }
            if !message.typedText.isEmpty { record.typedText = message.typedText }
            // The recording is only needed until the Mac has turned it into text.
            if message.isVoice, message.text.isEmpty, let audio = message.audio {
                let name = message.id.uuidString.lowercased() + ".pcm"
                if savedFiles.insert(name).inserted { outboxStore.writeFile(audio, name: name) }
                record.audioName = name
            }
            if !message.files.isEmpty {
                record.files = message.files.enumerated().map { offset, file in
                    let name = message.id.uuidString.lowercased() + "-\(offset)"
                    if savedFiles.insert(name).inserted { outboxStore.writeFile(file.data, name: name) }
                    return OutboxFileRef(name: name, fileName: file.fileName, contentType: file.contentType, isImage: file.isImage)
                }
            }
            return record
        }
        outboxStore.save(records)
        let kept = Set(records.flatMap { [$0.audioName].compactMap { $0 } + ($0.files ?? []).map(\.name) })
        savedFiles.formIntersection(kept)
        outboxStore.prune(keeping: kept)
    }

    /// Marks a message as waiting for the connection. A full outbox fails the new message instead, which then shows Retry.
    private func enqueue(_ id: UUID) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        if outbox[index].queuedAt == nil {
            guard outbox.filter({ $0.queuedAt != nil }).count < Self.outboxCapacity else {
                outbox[index].state = .failed("Too many messages are waiting to send. Delete some, or wait for your Mac.")
                return
            }
            outbox[index].queuedAt = now()
        }
        outbox[index].state = .waiting
        persistOutbox()
    }

    /// Removes a message that waits or failed before the Mac got it. A waiting message is also tried again at every reconnect, and
    /// it shows as sending while the try lasts, so a queued message can be deleted then too: `deliver` finds it gone and stops
    /// before the next step. A first send, which has not waited yet, cannot be taken back.
    func deleteQueued(_ id: UUID) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        let message = outbox[index]
        guard message.isWaiting || message.isFailed || (message.state == .sending && message.queuedAt != nil) else { return }
        outbox.remove(at: index)
        persistOutbox()
    }

    /// Sends the waiting messages again after `sessionRetryInterval`, for a session whose Mac was busy. One timer at a time.
    private func retryWhenIdle() {
        guard busyRetry == nil else { return }
        busyRetry = Task { [weak self] in
            try? await Task.sleep(for: self?.sessionRetryInterval ?? .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.busyRetry = nil
            await self.flushOutbox()
        }
    }

    override func stop() {
        busyRetry?.cancel()
        busyRetry = nil
        super.stop()
    }

    private func kickFlush() {
        guard !flushing else { return }
        Task { [weak self] in await self?.flushOutbox() }
    }

    override func handle(_ signal: EventSignal) async {
        // The socket's connect refresh repeats the read that launch just made. A read from the last two seconds covers it.
        let repeatsRead = signal == .connected && (lastRead.map { ContinuousClock.now - $0 < .seconds(2) } ?? false)
        if !repeatsRead { await super.handle(signal) }
        switch signal {
        // After a resume the replayed events are already applied, because the Mac sends them before `resumed`. The waiting messages go out now.
        case .connected, .resync, .resumed: kickFlush()
        default: break
        }
    }

    /// Sends the waiting messages one at a time, oldest first, each after the Mac answered the one before. It stops at the first
    /// message that cannot reach the Mac, so the order holds. A message the Mac refuses, or one older than `maxWaitingAge`, shows
    /// Retry and is skipped.
    func flushOutbox() async {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        while let index = outbox.firstIndex(where: \.isWaiting) {
            let message = outbox[index]
            if let queuedAt = message.queuedAt, now().timeIntervalSince(queuedAt) > Self.maxWaitingAge {
                outbox[index].state = .failed("Waited more than 24 hours, so it was not sent.")
                persistOutbox()
                continue
            }
            outbox[index].state = .sending
            outbox[index].restored = false
            // Messages the Mac showed while this one waited are not its copy.
            outbox[index].known = userItemIDs
            persistOutbox()
            let result = message.isTranscribing && message.audio != nil ? await sendSavedVoice(message.id) : await deliver(message.id)
            switch result {
            case .delivered, .refused: continue
            case .offline, .failed, .uploadFailed:
                // The user deleted this message during the try. Nothing went wrong with the Mac, so the messages behind it still go out.
                if !outbox.contains(where: { $0.id == message.id }) { continue }
                return
            }
        }
    }

    // MARK: Voice

    /// Sends the audio of a failed voice message again. Set by the app to `VoiceModel.resend`.
    @ObservationIgnored var resendVoice: (String) async -> Void = { _ in }

    /// Turns a saved recording into text on the Mac, without putting anything in the chat. Set by the app to
    /// `VoiceModel.transcribeSaved`. The phone sends the text itself afterwards, with the message id as the client id, so the Mac
    /// makes the message once however often the transcription ran.
    @ObservationIgnored var transcribeSaved: (String, Data) async -> SavedTranscript = { _, _ in .unreachable }

    /// True while an earlier message waits or is on its way from the outbox. A voice message recorded now goes behind it.
    /// True while a message waits for the Mac or is on its way to it. A chat with a Mac session is kept until this is false (sync step 4d).
    var hasUnsentMessages: Bool { outbox.contains { $0.isWaiting || $0.state == .sending } }

    var hasEarlierMessages: Bool { outbox.contains { $0.queuedAt != nil && ($0.isWaiting || $0.state == .sending) } }

    /// Sends a saved recording: the Mac transcribes it, then the phone sends the text with the attachments of the message.
    @discardableResult
    private func sendSavedVoice(_ id: UUID) async -> Delivery {
        guard let audio = outbox.first(where: { $0.id == id })?.audio else { return .failed }
        let result = await transcribeSaved(id.uuidString.lowercased(), audio)
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return .failed }
        switch result {
        case .text(let text):
            outbox[index].text = outbox[index].withTranscript(text)
            outbox[index].audio = nil
            outbox[index].known = userItemIDs
            persistOutbox()
            return await deliver(id)
        case .empty:
            discardSilent(id)
            return .delivered
        case .unreachable:
            enqueue(id)
            return outbox.contains { $0.id == id && $0.isWaiting } ? .offline : .failed
        case .failed(let reason):
            outbox[index].state = .failed(reason)
            persistOutbox()
            return .failed
        }
    }

    /// The Mac heard no speech. Nothing is sent, and the photos go back to the composer.
    private func discardSilent(_ id: UUID) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        let files = outbox[index].files, typed = outbox[index].typedText, quote = outbox[index].reply, quotedItem = outbox[index].quotedItem
        outbox.remove(at: index)
        // The reply, the typed text and the files go back to the composer, as when a typed send fails.
        if !typed.isEmpty { draft = draft.isEmpty ? typed : typed + "\n" + draft }
        if replyTo == nil, let quote, let item = quotedItem ?? items.first(where: { $0.id == quote.itemID }) { replyTo = item; replySelection = quote.selectionText }
        attachments = files.map { PendingAttachment(fileName: $0.fileName, contentType: $0.contentType, data: $0.data, isImage: $0.isImage) } + attachments
        persistOutbox()
    }

    /// Moves the draft, the staged attachments and the reply quote from the composer onto a voice message, and clears the composer.
    private func takeComposer(into message: inout OutgoingMessage) {
        message.local = true
        message.typedText = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        message.files += attachments.map { StagedFile(fileName: $0.fileName, contentType: $0.contentType, data: $0.data, isImage: $0.isImage) }
        message.reply = replyTo.map { RemoteReplyRef(itemID: $0.id, selectionText: replySelection) }
        message.quotedItem = replyTo
        draft = ""
        attachments = []
        replyTo = nil
        replySelection = nil
        uploadFailure = nil
    }

    /// Applies what happened to a voice message sent at once. The stream id is the message id, so the pending item is the one Stop made.
    func voiceEvent(_ event: VoiceModel.SendEvent) {
        func index(_ id: String) -> Int? { UUID(uuidString: id).flatMap { uuid in outbox.firstIndex { $0.id == uuid } } }
        switch event {
        case .started(let id, let carry):
            guard let uuid = UUID(uuidString: id), index(id) == nil else { return }
            var message = OutgoingMessage(id: uuid, text: "", date: Date(), state: .sending, known: userItemIDs)
            message.isVoice = true
            // Everything in the composer goes with the voice message as one message, the same as a typed send.
            if carry { takeComposer(into: &message) }
            outbox.append(message)
        case .text(let id, let text):
            // The text of a recording the phone sends itself. A recording with no speech sends nothing.
            guard let at = index(id), let uuid = UUID(uuidString: id) else { return }
            if text.isEmpty { return discardSilent(uuid) }
            outbox[at].text = outbox[at].withTranscript(text)
            outbox[at].spoken = isVoiceMode()
            outbox[at].voiceInput = true
            outbox[at].known = userItemIDs
            Task { [weak self] in await self?.deliver(uuid) }
        case .offline(let id, let audio):
            // The phone could not reach the Mac while it recorded. The recording waits like a typed message.
            guard let at = index(id), let uuid = UUID(uuidString: id) else { return }
            outbox[at].audio = audio
            outbox[at].spoken = isVoiceMode()
            outbox[at].voiceInput = true
            // Content added to the composer while it recorded goes with the message too.
            if !outbox[at].local { takeComposer(into: &outbox[at]) }
            outbox[at].local = true
            enqueue(uuid)
            kickFlush()
        case .transcribed(let id, let text):
            guard let at = index(id) else { return }
            outbox[at].text = text
            outbox[at].state = .sent
            reconcile()
        case .failed(let id, let reason):
            guard let at = index(id) else { return }
            outbox[at].state = .failed(reason)
        case .discarded(let id):
            outbox.removeAll { $0.id == UUID(uuidString: id) }
        case .lost(let id):
            // One state: the message waits and goes out again on its own, in order. It never shows as failed.
            guard let at = index(id), let uuid = UUID(uuidString: id), !outbox[at].text.isEmpty else { return }
            outbox[at].local = true
            outbox[at].spoken = isVoiceMode()
            outbox[at].voiceInput = true
            enqueue(uuid)
            kickFlush()
        }
    }

    private static func withTimeout<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw SendTimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }

    /// The sheet opened: failed rows count as seen.
    func openBackground() { seenFailures.formUnion(background.filter { $0.state == "failed" }.map(\.id)) }

    func stopBackground(_ id: String) async {
        await runReload({ try await self.client.stopBackground(id: id, agentId: self.agentId) })
    }

    func clearFinishedBackground() async {
        await runReload({ try await self.client.clearFinishedBackground(agentId: self.agentId) })
    }

    func stopTurn() async {
        await runReload({ try await self.client.stopChat(agentId: self.agentId) })
    }

    // MARK: Approvals and forms

    func decide(_ approval: RemoteApproval, allow: Bool, always: Bool = false) async {
        await runReload({ try await self.client.decide(approval: approval.id, allow: allow, always: always, agentId: self.agentId) })
    }

    /// The choice shows on the next frame. The Mac's answer settles it, and a refusal puts the old choice back with the Mac's reason.
    func answer(_ form: RemoteForm, field: String, _ value: RemoteFormAnswer) async {
        PhoneHopLog.mark("phone.form.tap")
        let before = pendingAnswers[form.id]?[field]
        pendingAnswers[form.id, default: [:]][field] = value
        let done = await run({ try await self.client.answer(form: form.id, answers: [field: value], agentId: self.agentId) }) != nil
        PhoneHopLog.mark(done ? "phone.form.ack" : "phone.form.failed")
        if done { await reload() }
        // Only this answer rolls back, and only if no later tap replaced it while the request was out.
        if pendingAnswers[form.id]?[field] == value {
            if done || before == nil { pendingAnswers[form.id]?[field] = nil } else { pendingAnswers[form.id]?[field] = before }
        }
        if pendingAnswers[form.id]?.isEmpty == true { pendingAnswers[form.id] = nil }
    }

    func submit(_ form: RemoteForm) async {
        await finish(form, mark: "submit") { try await self.client.submit(form: form.id, agentId: self.agentId) }
    }

    func skip(_ form: RemoteForm) async {
        await finish(form, mark: "skip") { try await self.client.skip(form: form.id, agentId: self.agentId) }
    }

    /// Submit and Skip show as pending at once. A refusal ends the pending state and leaves the answers as they were.
    private func finish(_ form: RemoteForm, mark: String, _ call: () async throws -> some Any) async {
        guard submittingForms.insert(form.id).inserted else { return }
        PhoneHopLog.mark("phone.form.\(mark)")
        let done = await run(call) != nil
        PhoneHopLog.mark(done ? "phone.form.ack" : "phone.form.failed")
        if done { await reload() }
        submittingForms.remove(form.id)
        if done { pendingAnswers[form.id] = nil }
    }

    // MARK: Threads

    func loadThreads() async {
        if let list = await run({ try await self.client.chatThreads(agentId: self.agentId) }) { threads = list }
    }

    /// One page of a saved session for the thread reader: the newest messages, or the ones before `before`.
    func thread(_ id: String, before: String? = nil) async -> RemoteChatThreadDetail? {
        await run { try await self.client.chatThread(id: id, limit: Self.pageSize, before: before, agentId: self.agentId) }
    }

    /// Makes a saved thread the Mac's chat. Returns true when the Mac did it; a 409 sets `conflictMessage` and returns false.
    @discardableResult
    func open(_ thread: RemoteChatThread) async -> Bool { await change { try await self.client.openThread(id: thread.id, agentId: self.agentId) } }

    @discardableResult
    func newChat() async -> Bool { await change { try await self.client.newChat(agentId: self.agentId) } }

    /// Applies one change to the Mac chat's settings. A 409 (a turn is running) sets `conflictMessage`. The snapshot reloads either way, so
    /// a rejected choice snaps back to what the Mac has.
    @discardableResult
    func setOptions(_ change: RemoteChatOptionsChange) async -> Bool {
        let done = await self.change { try await self.client.setChatOptions(change, agentId: self.agentId) }
        if !done { await reload() }
        return done
    }

    /// The error of the request `change` sent last, so a 409 from an earlier request cannot read as this one's.
    @ObservationIgnored private var lastChangeFailure: Error?

    override func didFail(_ error: Error) { lastChangeFailure = error }

    private func change(_ call: () async throws -> Void) async -> Bool {
        let shown = errorMessage
        lastChangeFailure = nil
        guard await run(call) != nil else {
            // A 409 is a conflict the sheet presents, not a banner: `run` put the Mac's words in `errorMessage`, so the old value returns.
            if case ClientError.api(409, _, let message)? = lastChangeFailure {
                conflictMessage = message
                errorMessage = shown
            }
            return false
        }
        await reload()
        return true
    }
}
