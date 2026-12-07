import IronPetKit
import SwiftUI

/// The phone's chat once it is set up. A session of a reachable Mac is a chat with that Mac (mockup 02), which brings its own
/// navigation. Any other synced session shows read-only in the phone's chat (mockup 03).
struct StandaloneContent: View {
    let agent: StandaloneAgentModel
    let voice: VoiceModel
    let sync: StandaloneSync
    var openSettings: (() -> Void)?
    /// Set when a computer's chat is on the other side of this one: the Chats list then offers to go back to it.
    var macChat: PhoneMacChatLink?

    var body: some View {
        let devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current)
        if let session = agent.syncedSession, case .online(let pairing) = devices.access(owner: session.owner) {
            MacSessionChatView(agent: agent, sync: sync, macChat: macChat, session: session, pairing: pairing, device: devices.device(session.owner).label)
                .id("\(session.id)-\(pairing.deviceID)-\(pairing.token.hashValue)")
        } else {
            NavigationStack {
                StandaloneChatView(agent: agent, voice: voice, sync: sync, openSettings: openSettings, macChat: macChat)
            }
        }
    }
}

/// The chat with the agent on this phone, with no computer involved.
struct StandaloneChatView: View {
    let agent: StandaloneAgentModel
    let voice: VoiceModel
    let sync: StandaloneSync
    /// Opens Settings, where the API key and the model are. Nil when the screen has no Settings to open.
    var openSettings: (() -> Void)?
    var macChat: PhoneMacChatLink?
    @State private var draft = ""
    @State private var showsHistory = false

    /// The open session of another device, with the notice that says why it is read-only here. Nil for the phone's own conversation.
    private var readOnly: (session: StoredConversation, device: PhoneSessionDevice, notice: String, ranOn: RanOnLabels)? {
        guard let session = agent.syncedSession else { return nil }
        let devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current)
        let device = devices.device(session.owner)
        let ranOn = devices.ranOnLabels(sessionOwner: session.owner)
        switch devices.access(owner: session.owner) {
        case .readOnly(let notice): return (session, device, notice, ranOn)
        // A reachable Mac's session is a chat with that Mac, which the root shows instead. Until it does, nothing is sent from here.
        case .online, .local: return (session, device, "\(device.name) runs this chat.", ranOn)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let readOnly {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(readOnly.session.messages.enumerated()), id: \.offset) { _, message in
                            SyncedSessionRow(message: message, device: readOnly.device, ranOn: readOnly.ranOn)
                        }
                    }.padding(16)
                }.defaultScrollAnchor(.bottom)
                SessionNotice(text: readOnly.notice, symbol: readOnly.device.symbol, newChat: { agent.newConversation() })
            } else if agent.messages.isEmpty {
                ContentUnavailableView("Ask the agent on this phone", systemImage: SharedSymbols.chat,
                                       description: Text("It adds inbox items, keeps memory, reads the calendar and answers without a computer."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(agent.messages) { PhoneAgentRow(message: $0) }
                    }.padding(16)
                }.defaultScrollAnchor(.bottom)
            }
            VoiceNotice(voice: voice)
            if readOnly == nil, !agent.canChat {
                // A phone session needs the agent's key. A computer's sessions do not, so this is a line and not a gate.
                VStack(alignment: .leading, spacing: 6) {
                    Label("This phone's agent needs an API key and a model.", systemImage: SharedSymbols.warning).font(.footnote)
                    if let openSettings {
                        Button("Open Settings", action: openSettings).font(.footnote).accessibilityIdentifier("standalone-open-settings")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 8)
                .background(.thinMaterial).accessibilityElement(children: .contain).accessibilityIdentifier("standalone-needs-key")
            }
            if readOnly != nil {
                // The input stays where it is, dimmed, as in mockup 03.
                TextField("Message", text: .constant(""), axis: .vertical).lineLimit(1...5).textFieldStyle(.roundedBorder)
                    .disabled(true).padding(12).accessibilityIdentifier("standalone-input")
            } else if voice.state == .recording {
                VoiceRecordingBar(voice: voice)
            } else {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Message", text: $draft, axis: .vertical).lineLimit(1...5).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("standalone-input").onSubmit(send)
                        .onChange(of: draft) { _, _ in voice.userTyped() }
                    MicButton(voice: voice)
                    VoiceModeButton(voice: voice)
                    Button(action: agent.isRunning ? agent.cancelRun : send) {
                        Image(systemName: agent.isRunning ? SharedSymbols.stop : SharedSymbols.send)
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("standalone-send")
                }.padding(12)
            }
        }
        .navigationTitle(agent.settings.petName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    // The session that is open, with the device that runs it when it is another device's.
                    if let readOnly {
                        Section {
                            Text(readOnly.session.title).accessibilityIdentifier("chat-session-title")
                            Label(readOnly.device.name, systemImage: readOnly.device.symbol).accessibilityIdentifier("chat-session-device")
                        }
                    }
                    Button("New conversation", systemImage: SharedSymbols.newChat) { agent.newConversation() }
                    Button("Chats", systemImage: SharedSymbols.history) { showsHistory = true }.accessibilityIdentifier("standalone-history-button")
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityIdentifier("standalone-menu")
            }
        }
        .sheet(isPresented: $showsHistory) { StandaloneHistoryView(agent: agent, sync: sync, macChat: macChat) }
        .onAppear {
            // Dictation lands in the box, where the user can fix it before sending.
            voice.onTranscript = { text, mode in if mode == .draft { draft = draft.isEmpty ? text : draft + " " + text } }
            agent.speech.refresh()
        }
        .onDisappear { voice.stop() }
        .themedScreen()
        // A container, so the notice and the rows keep their own identifiers under this one.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("standalone-chat")
        .alert(agent.approvals.pending?.title ?? "", isPresented: Binding(get: { agent.approvals.pending != nil }, set: { if !$0, agent.approvals.pending != nil { agent.approvals.answer(false) } })) {
            Button("Allow") { agent.approvals.answer(true) }
            Button("Deny", role: .cancel) { agent.approvals.answer(false) }
        } message: { Text(agent.approvals.pending?.detail ?? "") }
    }

    private func send() {
        let text = draft
        draft = ""
        agent.send(text)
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
    var macChat: PhoneMacChatLink?

    init(agent: StandaloneAgentModel, sync: StandaloneSync, macChat: PhoneMacChatLink? = nil, session: StoredConversation, pairing: PairedDevice, device: RemoteDeviceLabel) {
        self.agent = agent
        self.sync = sync
        self.macChat = macChat
        sessionID = session.id
        // The chat outlives this screen while a message in it waits for the Mac, and comes back when the session is opened again.
        let model = agent.sessionChats.model(session: session.id, pairing: pairing, agentID: agent.chats.agentID(of: session.id), device: device)
        model.ranOnLabels = sync.sessionDevices(thisDevice: PhoneDeviceName().current).ranOnLabels(sessionOwner: session.owner)
        _model = State(initialValue: model)
    }

    var body: some View {
        ChatView(model: model, petName: agent.settings.petName, showChats: { showsChats = true })
            .sheet(isPresented: $showsChats) { StandaloneHistoryView(agent: agent, sync: sync, macChat: macChat) }
            .onDisappear { agent.sessionChats.release(session: sessionID) }
            .accessibilityIdentifier("mac-session-chat")
    }
}
