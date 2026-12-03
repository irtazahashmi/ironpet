import IronPetKit
import SwiftUI

/// The phone running on its own: the setup first, then the chat with the phone agent.
struct StandaloneRoot: View {
    let model: AppModel
    @State private var agent = StandaloneAgentModel()
    @State private var progress: OnboardingProgress? = StandaloneSettings().onboarding

    var body: some View {
        if progress?.finished == true {
            NavigationStack {
                StandaloneChatView(agent: agent, switchToRemote: { model.choose(.remote) })
            }
        } else {
            StandaloneOnboardingView(agent: agent, model: model, finished: { progress = $0 })
        }
    }
}

/// The chat with the agent on this phone, with no computer involved.
struct StandaloneChatView: View {
    let agent: StandaloneAgentModel
    let switchToRemote: () -> Void
    @State private var draft = ""
    @State private var showsSettings = false

    var body: some View {
        VStack(spacing: 0) {
            if agent.messages.isEmpty {
                ContentUnavailableView("Ask the agent on this phone", systemImage: SharedSymbols.chat,
                                       description: Text("It adds inbox items, keeps memory, reads the calendar and answers without a computer."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(agent.messages) { PhoneAgentRow(message: $0) }
                    }.padding(16)
                }.defaultScrollAnchor(.bottom)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: $draft, axis: .vertical).lineLimit(1...5).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("standalone-input").onSubmit(send)
                Button(action: agent.isRunning ? agent.cancelRun : send) {
                    Image(systemName: agent.isRunning ? SharedSymbols.stop : SharedSymbols.send)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("standalone-send")
            }.padding(12)
        }
        .navigationTitle(agent.settings.petName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("New conversation", systemImage: SharedSymbols.newChat) { agent.newConversation() }
                    Button("Settings", systemImage: SharedSymbols.settings) { showsSettings = true }.accessibilityIdentifier("standalone-settings-button")
                    Button("Use a computer", systemImage: "desktopcomputer", action: switchToRemote)
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityIdentifier("standalone-menu")
            }
        }
        .sheet(isPresented: $showsSettings) { StandaloneSettingsView(agent: agent, switchToRemote: switchToRemote) }
        .themedScreen()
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

/// The phone's setup. It walks `OnboardingStep.phone` with the same `OnboardingFlow` the Mac uses, and the progress survives a quit.
struct StandaloneOnboardingView: View {
    let agent: StandaloneAgentModel
    let model: AppModel
    let finished: (OnboardingProgress) -> Void
    @State private var flow: OnboardingFlow
    @State private var routing: ModelRouting
    @State private var separateSummary: Bool
    @State private var about: [AboutYouQuestion: AboutYouAnswer]
    @State private var petID: String
    @State private var petName: String
    private let pets = StandalonePet.bundled()
    /// The Keychain is not observable, so a saved key bumps this and the footer reads it again.
    @State private var keyRevision = 0

    init(agent: StandaloneAgentModel, model: AppModel, finished: @escaping (OnboardingProgress) -> Void) {
        self.agent = agent
        self.model = model
        self.finished = finished
        let settings = agent.settings
        _flow = State(initialValue: OnboardingFlow(progress: settings.onboarding ?? OnboardingProgress(), steps: OnboardingStep.phone))
        _routing = State(initialValue: agent.routing)
        _separateSummary = State(initialValue: agent.routing.summary != nil)
        _about = State(initialValue: settings.aboutYou)
        _petID = State(initialValue: settings.petID)
        _petName = State(initialValue: settings.petName)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(flow.current.indicator).font(.footnote).foregroundStyle(.secondary).padding(.top, 8)
                    .accessibilityIdentifier("onboarding-indicator")
                Form { content }
                footer
            }
            .navigationTitle("Set up IronPet")
            .navigationBarTitleDisplayMode(.inline)
            .themedScreen()
        }
        .accessibilityIdentifier("standalone-onboarding")
    }

    @ViewBuilder private var content: some View {
        switch flow.current {
        case .welcome:
            Section {
                Text("IronPet runs on this phone. You bring an API key, and nothing needs a computer.").accessibilityIdentifier("onboarding-welcome")
            }
        case .agent:
            ProviderFields(title: "Chat", keys: agent.keys, config: $routing.chat, idPrefix: "chat", keySaved: { keyRevision += 1 })
            Section {
                Toggle("Use another model for meeting summaries", isOn: $separateSummary).accessibilityIdentifier("summary-toggle")
            }
            if separateSummary {
                ProviderFields(title: "Meeting summaries", keys: agent.keys, config: Binding(get: { routing.summary ?? routing.chat }, set: { routing.summary = $0 }), idPrefix: "summary", keySaved: { keyRevision += 1 })
            }
        case .apps:
            ComposioSection(model: agent.composio)
        case .voice:
            Section("Voice") { Text("Dictation and spoken replies can run on this phone or through an API. You can set this up later in Settings.") }
        case .aboutYou:
            ForEach(AboutYouQuestion.allCases, id: \.self) { question in
                Section(question.prompt) { chips(question) }
            }
        case .pet:
            StandalonePetStep(petID: $petID, petName: $petName, pets: pets)
        case .screen, .openAtLogin:
            // The phone has no screen to read and no login to open at, so `OnboardingStep.phone` leaves these steps out.
            EmptyView()
        case .ready:
            Section("Ready") {
                ForEach(flow.summary, id: \.step) { row in
                    LabeledContent(row.step.title, value: row.detail ?? "Skipped")
                }
            }
        }
    }

    private func chips(_ question: AboutYouQuestion) -> some View {
        ForEach(question.chips, id: \.self) { chip in
            let picked = about[question]?.picks.contains(chip) == true
            Button {
                var answer = about[question] ?? AboutYouAnswer()
                if picked { answer.picks.removeAll { $0 == chip } } else if question.multiple { answer.picks.append(chip) } else { answer.picks = [chip] }
                about[question] = answer
            } label: {
                HStack { Text(chip); Spacer(); if picked { Image(systemName: "checkmark") } }
            }.foregroundStyle(.primary)
        }
    }

    private var footer: some View {
        HStack {
            if flow.canGoBack { Button("Back") { flow.back(); save() }.accessibilityIdentifier("onboarding-back") }
            Spacer()
            if flow.canSkip { Button("Skip") { flow.skip(); save() }.accessibilityIdentifier("onboarding-skip") }
            Button(flow.isLast ? "Start" : "Continue", action: advance)
                .buttonStyle(.borderedProminent).disabled(!canContinue).accessibilityIdentifier("onboarding-next")
        }.padding()
    }

    private var canContinue: Bool {
        _ = keyRevision
        return flow.current != .agent || StandaloneAgentModel.ready(routing.chat, keys: agent.keys)
    }

    private func advance() {
        switch flow.current {
        case .apps:
            if let answer = agent.composio.onboardingApps.answer { flow.answer(answer) }
        case .pet:
            agent.settings.petID = petID
            agent.settings.petName = petName
            let name = agent.settings.petName
            flow.answer(pets.first { $0.id == petID }.map { "\($0.name), called \(name)" } ?? name)
        case .agent:
            if !separateSummary { routing.summary = nil }
            agent.setRouting(routing)
            flow.answer(routing.chat.provider.label + " · " + routing.chat.model)
        case .aboutYou:
            agent.settings.aboutYou = about
            let saved = agent.saveAboutYou(about)
            if saved > 0 { flow.answer(AboutYouQuestion.readyLine(saved: saved)) }
        default: break
        }
        if flow.isLast {
            flow.finish()
            agent.settings.onboarding = flow.progress
            finished(flow.progress)
        } else {
            flow.next()
            save()
        }
    }

    private func save() { agent.settings.onboarding = flow.progress }
}

private extension AboutYouQuestion {
    static func readyLine(saved: Int) -> String { saved == 1 ? "1 answer saved to memory" : "\(saved) answers saved to memory" }
}
