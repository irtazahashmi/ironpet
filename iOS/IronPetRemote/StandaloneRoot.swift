import IronPetKit
import SwiftUI

/// The phone's chat once it is set up. A phone session, one that talks to the phone's own agent, is the same chat screen as a computer's
/// session (`ChatView`). A session of a reachable Mac is a chat with that Mac (mockup 02), which brings its own navigation. Any other
/// synced session shows read-only (mockup 03).
struct StandaloneContent: View {
    let agent: StandaloneAgentModel
    let voice: VoiceModel
    let sync: StandaloneSync
    var openSettings: (() -> Void)?

    var body: some View {
        if let target = sync.macChats.open {
            // The Mac's own chat or one of its agents, opened from the Chats list.
            MacOwnChatView(agent: agent, sync: sync, target: target)
                .id("\(target.key)-\(target.pairing.token.hashValue)")
        } else if let session = agent.syncedSession {
            let devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current)
            if case .online(let pairing) = devices.access(owner: session.owner) {
                MacSessionChatView(agent: agent, sync: sync, session: session, pairing: pairing, device: devices.device(session.owner).label)
                    .id("\(session.id)-\(pairing.deviceID)-\(pairing.token.hashValue)")
            } else {
                NavigationStack { SyncedSessionView(agent: agent, sync: sync, session: session) }
            }
        } else {
            PhoneSessionChatView(agent: agent, voice: voice, sync: sync, openSettings: openSettings)
        }
    }
}

/// A chat with the agent on this phone, in the screen a computer's session uses. The phone's agent answers the same routes the Mac does
/// (`PhoneChatServer`), so the transcript, the composer, scrolling, stop, markdown and the speaker button are the shared ones. What the
/// agent cannot do yet, reading attachments, is left out of the composer.
struct PhoneSessionChatView: View {
    let agent: StandaloneAgentModel
    let voice: VoiceModel
    let sync: StandaloneSync
    /// Opens Settings, where the API key and the model are. Nil when the screen has no Settings to open.
    var openSettings: (() -> Void)?
    @State private var showsHistory = false
    @State private var avatar: CGImage?

    var body: some View {
        let chat = agent.phoneChat
        ChatView(model: chat, avatar: avatar, petName: agent.pet.name, showChats: { showsHistory = true }, openSettings: agent.canChat ? nil : openSettings)
            .environment(voice)
            .sheet(isPresented: $showsHistory) { StandaloneHistoryView(agent: agent, sync: sync) }
            .onAppear {
                // Dictation lands in the box, where the user can fix it before sending, and a spoken message goes in as the Mac's does.
                voice.onTranscript = { text, mode in if mode == .draft { chat.insertDictation(text) } }
                voice.onSend = { chat.voiceEvent($0) }
                voice.hasComposerContent = { chat.hasComposerContent }
                voice.hasEarlierMessages = { chat.hasEarlierMessages }
                voice.replyText = { id in chat.items.first { $0.id == id }?.text }
                chat.isVoiceMode = { voice.voiceModeOn }
                avatar = StandalonePet.bundled().first { $0.id == agent.pet.id }?.face
                // A tool line that ran on a Mac says so, as in a session of a computer.
                chat.ranOnLabels = sync.sessionDevices(thisDevice: PhoneDeviceName().current).ranOnLabels(sessionOwner: nil)
                agent.speech.refresh()
                chat.start()
            }
            .onDisappear { voice.stop(); chat.stop() }
            // A container, so the notice and the rows keep their own identifiers under this one.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("standalone-chat")
    }
}

/// A session of another device that no device can send into from here: its lines, the notice that says why, and a dimmed input.
struct SyncedSessionView: View {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    let session: StoredConversation
    @State private var showsHistory = false

    var body: some View {
        let devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current)
        let device = devices.device(session.owner)
        let notice: String = {
            switch devices.access(owner: session.owner) {
            case .readOnly(let notice): return notice
            // A reachable Mac's session is a chat with that Mac, which the root shows instead. Until it does, nothing is sent from here.
            case .online, .local: return "\(device.name) runs this chat."
            }
        }()
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(session.messages.enumerated()), id: \.offset) { _, message in
                        SyncedSessionRow(message: message, device: device, ranOn: devices.ranOnLabels(sessionOwner: session.owner))
                    }
                }.padding(16)
            }.defaultScrollAnchor(.bottom)
            SessionNotice(text: notice, symbol: device.symbol, newChat: { agent.newConversation() })
            // The input stays where it is, dimmed, as in mockup 03.
            TextField("Message", text: .constant(""), axis: .vertical).lineLimit(1...5).textFieldStyle(.roundedBorder)
                .disabled(true).padding(12).accessibilityIdentifier("standalone-input")
        }
        .navigationTitle(agent.pet.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    // The session that is open, with the device that runs it.
                    Section {
                        Text(session.title).accessibilityIdentifier("chat-session-title")
                        Label(device.name, systemImage: device.symbol).accessibilityIdentifier("chat-session-device")
                    }
                    Button("New conversation", systemImage: SharedSymbols.newChat) { agent.newConversation() }
                    Button("Chats", systemImage: SharedSymbols.history) { showsHistory = true }.accessibilityIdentifier("standalone-history-button")
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityIdentifier("standalone-menu")
            }
        }
        .sheet(isPresented: $showsHistory) { StandaloneHistoryView(agent: agent, sync: sync) }
        .themedScreen()
        // A container, so the notice and the rows keep their own identifiers under this one.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("standalone-chat")
    }
}

/// One line of a session synced from another device. An image stays on that device, so its line says where it is (sync step 4d). A
/// reachable Mac's session is a chat with that Mac, which fetches its images; this view only shows sessions no device can send them for.
struct SyncedSessionRow: View {
    let message: StoredChatMessage
    let device: PhoneSessionDevice
    /// Says where a tool line ran when it was not on the device that runs the session.
    var ranOn: RanOnLabels?

    var body: some View {
        if message.image != nil {
            Label("The image is on \(device.name).", systemImage: SharedSymbols.imageElsewhere)
                .font(.callout).foregroundStyle(.secondary).padding(10)
                .background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("synced-image-placeholder")
        } else {
            PhoneAgentRow(message: PhoneChatMessage(role: Self.role(message.role), text: message.text, run: message.run),
                          ranOn: ranOn?.label(message.run))
        }
    }

    private static func role(_ stored: StoredChatMessage.Role) -> PhoneChatMessage.Role {
        switch stored { case .user: .user; case .assistant: .assistant; case .tool: .tool; case .error: .error }
    }
}

/// A session of a reachable Mac, as a chat with that Mac (mockup 02): the remote chat screen, sending into the session by id. The Mac
/// runs every turn and streams its reply over the event socket. Nothing is stored here; the session comes back through sync. The menu's
/// Chats opens the phone's own Chats list.
struct MacSessionChatView: View {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    @State private var model: ChatModel
    @State private var showsChats = false
    private let sessionID: String
    @Environment(VoiceModel.self) private var voice: VoiceModel?

    init(agent: StandaloneAgentModel, sync: StandaloneSync, session: StoredConversation, pairing: PairedDevice, device: RemoteDeviceLabel) {
        self.agent = agent
        self.sync = sync
        sessionID = session.id
        // The chat outlives this screen while a message in it waits for the Mac, and comes back when the session is opened again.
        let model = agent.sessionChats.model(session: session.id, pairing: pairing, agentID: agent.chats.agentID(of: session.id), device: device)
        model.ranOnLabels = sync.sessionDevices(thisDevice: PhoneDeviceName().current).ranOnLabels(sessionOwner: session.owner)
        model.showSyncedCopy(session.messages)
        _model = State(initialValue: model)
    }

    var body: some View {
        ChatView(model: model, petName: agent.pet.name, showChats: { showsChats = true })
            .sheet(isPresented: $showsChats) { StandaloneHistoryView(agent: agent, sync: sync) }
            .onAppear { if let voice { model.wireVoice(voice) } }
            .onDisappear { agent.sessionChats.release(session: sessionID) }
            .accessibilityIdentifier("mac-session-chat")
    }
}

/// The Mac's own chat, or one of its agents, as the Chats list opens it (`MacChats`): the remote chat screen with no session id, so it
/// follows the chat the Mac has open. The menu's Chats opens the phone's own Chats list.
struct MacOwnChatView: View {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    private let target: MacChatTarget
    @State private var model: ChatModel
    @State private var showsChats = false
    @Environment(VoiceModel.self) private var voice: VoiceModel?

    init(agent: StandaloneAgentModel, sync: StandaloneSync, target: MacChatTarget) {
        self.agent = agent
        self.sync = sync
        self.target = target
        let device = RemoteDeviceLabel(name: target.pairing.displayName, symbol: SharedSymbols.sourceMac)
        _model = State(initialValue: agent.sessionChats.model(pairing: target.pairing, agentID: target.agentID, device: device))
    }

    var body: some View {
        ChatView(model: model, petName: agent.pet.name, showChats: { showsChats = true })
            .sheet(isPresented: $showsChats) { StandaloneHistoryView(agent: agent, sync: sync) }
            .onAppear { if let voice { model.wireVoice(voice) } }
            .onDisappear { agent.sessionChats.release(session: target.key) }
            .accessibilityIdentifier("mac-own-chat")
    }
}

extension ChatModel {
    /// Connects a Mac chat to the voice model the tabs share, as the computer's tabs did: dictation lands in the box, a spoken message
    /// goes in as a typed one, and a saved recording is sent again or transcribed through it.
    func wireVoice(_ voice: VoiceModel) {
        voice.onTranscript = { [weak self] text, mode in if mode == .draft { self?.insertDictation(text) } }
        voice.onSend = { [weak self] in self?.voiceEvent($0) }
        voice.hasComposerContent = { [weak self] in self?.hasComposerContent ?? false }
        voice.hasEarlierMessages = { [weak self] in self?.hasEarlierMessages ?? false }
        voice.replyText = { [weak self] id in self?.items.first { $0.id == id }?.text }
        voice.missedReplies = { [weak self] in
            guard let self else { return (false, []) }
            await self.reload()
            let items = self.items
            let lastUser = items.lastIndex { $0.kind == "user" }
            let after = lastUser.map { items[items.index(after: $0)...] } ?? items[...]
            return (self.running, after.filter { $0.kind == "assistant" }.map(\.id))
        }
        isVoiceMode = { [weak voice] in voice?.voiceModeOn ?? false }
        resendVoice = { [weak voice] in await voice?.resend($0) }
        transcribeSaved = { [weak voice] in await voice?.transcribeSaved($0, $1) ?? .unreachable }
    }
}
