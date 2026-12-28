import IronPetKit
import AppKit
import Combine
import IronPetCore
import SwiftUI
import IronPetMacServer

/// The first-launch window: a short conversation with the pet, one step at a time, ending on a ready screen. Nothing outside
/// `~/.ironpet` changes until a step asks the user to confirm.
@MainActor
final class OnboardingWindow: NSObject, NSWindowDelegate {
    private static let legacyCompletedKey = "setupCompleted"

    /// First launch: no saved progress and no config.json (one brought from another Mac counts as set up), or saved progress
    /// that is not finished yet.
    static var isNeeded: Bool {
        OnboardingStore().isNeeded(configExists: FileManager.default.fileExists(atPath: Config.file.path),
                                   legacyCompleted: UserDefaults.standard.bool(forKey: legacyCompletedKey))
    }

    private let model: OnboardingModel
    private var window: NSWindow?
    private let onFinish: () -> Void

    /// `onFinish` runs once, when the user presses Not now or Start. `openSettings` gets a Settings page tag. `creation` draws
    /// a pet in the background and belongs to the app, so it keeps going after this window closes. `saveAboutYou` writes the
    /// About you answers to memory and the nudge settings, and returns where each fact landed.
    init(agent: OnboardingAgentModel, composio: ComposioAPI, connections: ConnectionsAPI, connectFlow: ConnectFlow, creation: PetCreation, openSettings: @escaping (String) -> Void,
         saveAboutYou: @escaping (AboutYou, [AboutYouQuestion: Int64]) -> [AboutYouQuestion: Int64],
         voiceKey: VoiceKey, previewVoice: @escaping (String) async throws -> Void,
         onFinish: @escaping () -> Void) {
        let store = OnboardingStore()
        model = OnboardingModel(flow: OnboardingFlow(progress: store.load() ?? OnboardingProgress()), store: store, agent: agent,
                                pet: PetStepModel(creation: creation), composio: composio, connections: connections, connectFlow: connectFlow, openSettings: openSettings,
                                voiceKey: voiceKey, previewVoice: previewVoice)
        model.saveAboutYou = saveAboutYou
        self.onFinish = onFinish
        super.init()
        model.onFinish = { [weak self] in self?.finish() }
    }

    /// The app forwards every state change of the pet drawing, so the step and the ready summary follow it.
    func petCreationChanged(_ state: PetCreation.State) { model.creationChanged(state) }

    func show() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: OnboardingView(model: model)))
        OwnWindowRegistry.shared.register(window, name: DesktopOwnWindows.label, role: .covering)
        window.title = "Welcome to ironpet"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        // The title stays for accessibility and the e2e test; the header draws its own name.
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Closing on the welcome counts as Not now. Closing later keeps the progress, so the next launch resumes there. Either
    /// way the window is gone, so `onFinish` runs and the app stops waiting for it.
    func windowWillClose(_ notification: Notification) {
        guard window != nil else { return }
        window = nil
        model.screen.cancel()
        if model.flow.current == .welcome {
            model.finish()
        } else {
            model.save()
            onFinish()
        }
    }

    private func finish() {
        let window = self.window
        self.window = nil
        window?.close()
        onFinish()
    }
}

@MainActor
final class OnboardingModel: ObservableObject {
    @Published private(set) var flow: OnboardingFlow
    let pet: PetStepModel
    let openSettings: (String) -> Void
    let screen: ScreenStepModel
    let login: LoginStepModel
    var onFinish: () -> Void = {}
    let composio: ComposioAPI
    /// The apps connected straight to their own servers, and the flow every Connect press runs.
    let connections: ConnectionsAPI
    let connect: ConnectFlow
    let agent: OnboardingAgentModel
    private let store: OnboardingStore
    private var forwarding: Set<AnyCancellable> = []

    // The Voice step. See OnboardingVoiceStep.swift for the actions.
    let voiceModels: OnDeviceVoiceModels
    let voiceKey: VoiceKey
    let previewVoice: (String) async throws -> Void
    var voiceCheck = VoiceAPICheck()
    /// The card the user has highlighted and not confirmed yet.
    @Published var voiceSelection: VoiceChoice?
    @Published var apiURL = ""
    @Published var apiChecking = false
    @Published var apiError: String?
    @Published var tryingVoice = false
    @Published var tryError: String?
    /// The voice settings from before the user chose on-device, put back by Not now.
    var voiceBeforeChoice: Config.Voice?

    // The About you chat. It is not saved with the progress: a quit mid-way asks the questions again.
    @Published private(set) var aboutYou = AboutYou()
    @Published var draftPicks: [String] = []
    @Published var draftOther = ""
    @Published var otherOpen = false
    @Published var choosingChange = false
    private var savedFacts: [AboutYouQuestion: Int64] = [:]
    var saveAboutYou: (AboutYou, [AboutYouQuestion: Int64]) -> [AboutYouQuestion: Int64] = { _, _ in [:] }

    init(flow: OnboardingFlow, store: OnboardingStore, agent: OnboardingAgentModel, pet: PetStepModel, composio: ComposioAPI, connections: ConnectionsAPI? = nil, connectFlow: ConnectFlow? = nil, screen: ScreenStepModel? = nil, login: LoginStepModel? = nil,
         openSettings: @escaping (String) -> Void,
         voiceModels: OnDeviceVoiceModels? = nil, voiceKey: VoiceKey = .unsupported,
         previewVoice: @escaping (String) async throws -> Void = { _ in }) {
        let screen = screen ?? ScreenStepModel()
        self.flow = flow
        self.store = store
        self.agent = agent
        self.pet = pet
        self.composio = composio
        let connections = connections ?? ConnectionsAPI(secrets: ConnectionSecrets(store: InMemorySecretStore()), composio: composio)
        self.connections = connections
        self.connect = connectFlow ?? ConnectFlow(composio: composio, connections: connections, browser: { BrowserSignIn.browser() },
                                                  open: { NSWorkspace.shared.open($0) })
        self.screen = screen
        self.login = login ?? LoginStepModel()
        self.openSettings = openSettings
        self.voiceModels = voiceModels ?? .shared
        self.voiceKey = voiceKey
        self.previewVoice = previewVoice
        voiceSelection = Self.confirmedVoice(flow)
        if voiceSelection == .api { apiURL = SettingsAPI.live.config.voice.baseUrl }
        screen.onDone = { [weak self] summary in
            guard let self, self.flow.current == .screen else { return }
            self.flow.answer(summary)
            self.next()
        }
        // The footer's Continue follows the Composio sign-in and the agent detection, so a change in either redraws this model's views.
        composio.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &forwarding)
        connections.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &forwarding)
        connect.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &forwarding)
        agent.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &forwarding)
    }

    /// The apps the step offers, with the ones connected so far, whichever way each connects.
    var apps: OnboardingAppTiles {
        OnboardingAppTiles(connected: ConnectAppsModel(composio: composio, connections: connections).connectedSlugs)
    }

    /// Continue. The pet step first records its answer and starts a drawing when the user described one; nothing waits for it.
    func advance() {
        if flow.current == .pet { commitPet() }
        if flow.current == .openAtLogin {
            guard login.confirm() else { return }
            flow.answer(login.answer)
        }
        // The Agent step has three screens, so it moves on only after the last one saves.
        guard flow.current == .agent else { return next() }
        Task { [weak self] in
            guard let self, let line = await agent.advance() else { return }
            flow.answer(line)
            next()
        }
    }

    private func commitPet() {
        let text = pet.trimmedDescription
        switch pet.creation {
        case .creating: return
        case .ready(let described, _) where described == text: return
        case .failed where !text.isEmpty: pet.petCreation.acknowledge()
        default: break
        }
        guard !text.isEmpty else { flow.answer(pet.selectedName); return }
        flow.answer("\(pet.selectedName) for now, drawing \"\(text)\"")
        pet.petCreation.start(description: text)
    }

    /// A drawing finished or failed. The answer follows, also on the ready screen, because the user is usually past the step.
    func creationChanged(_ state: PetCreation.State) {
        pet.creationChanged(state)
        switch state {
        case .ready(_, let name): flow.answer("\(name), drawn from your description", for: .pet); save()
        case .failed: flow.answer(pet.selectedName, for: .pet); save()
        case .idle, .creating: break
        }
    }

    /// Records the current step's answer for the ready screen.
    func answer(_ text: String) { flow.answer(text); save() }

    /// Records what the current step settled before moving on. The Apps step answers with the apps connected so far.
    func next() {
        if flow.current == .apps, let answer = apps.answer { flow.answer(answer) }
        screen.cancel()
        flow.next()
        save()
    }

    /// Back inside the Agent step first, then to the previous step.
    func back() {
        screen.cancel()
        if flow.current == .agent, agent.back() { return }
        flow.back()
        save()
    }

    func skip() { screen.cancel(); flow.skip(); save() }

    /// Not now and Start. The flow is saved as finished so it never opens again.
    func finish() {
        flow.finish()
        save()
        onFinish()
    }

    func save() { store.save(flow.progress) }

    // MARK: About you

    var changing: Bool { aboutYou.isChanging }

    /// Picks and typed words in the draft, counting "Something else" once when it has text.
    var draftCount: Int { draftPicks.count + (draftOther.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : 1) }

    /// A chip. A single-choice question answers at once, a multiple one toggles the chip and waits for Continue.
    func chooseChip(_ chip: String) {
        guard let question = aboutYou.question else { return }
        if question.multiple {
            if let at = draftPicks.firstIndex(of: chip) { draftPicks.remove(at: at) } else { draftPicks.append(chip) }
        } else {
            aboutYou.answer(picks: [chip])
            resetDraft()
        }
    }

    /// Sends the draft as the answer. Does nothing while it is empty.
    func submitDraft() {
        guard let question = aboutYou.question, draftCount > 0 else { return }
        let order = question.chips
        aboutYou.answer(picks: draftPicks.sorted { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }, other: draftOther)
        resetDraft()
    }

    /// Asks `question` again with the old answer in the draft.
    func startChange(_ question: AboutYouQuestion) {
        aboutYou.change(question)
        choosingChange = false
        let old = aboutYou.answers[question]
        draftPicks = question.multiple ? old?.picks ?? [] : []
        draftOther = old?.other ?? ""
        otherOpen = !draftOther.isEmpty
    }

    /// "Sounds good" and Continue on the summary: saves the answers, sets the nudge settings and moves on.
    func confirmAboutYou() {
        guard aboutYou.question == nil else { return }
        savedFacts = saveAboutYou(aboutYou, savedFacts)
        flow.answer(AboutYou.readyLine(saved: savedFacts.count))
        flow.next()
        save()
    }

    /// "Skip questions" and "Not now". Memory and settings stay as they were.
    func skipAboutYou() {
        aboutYou = AboutYou()
        resetDraft()
        flow.skip()
        save()
    }

    private func resetDraft() {
        draftPicks = []
        draftOther = ""
        otherOpen = false
    }
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    /// Watched here so the ready screen follows a download that is still running.
    @ObservedObject private var voiceModels: OnDeviceVoiceModels
    @ObservedObject private var settings = SettingsAPI.live

    init(model: OnboardingModel) {
        self.model = model
        _voiceModels = ObservedObject(wrappedValue: model.voiceModels)
    }

    private var step: OnboardingStep { model.flow.current }
    /// The Apps step needs one connected app before Continue. Skip is the way past it.
    private var canContinue: Bool {
        step != .apps || model.apps.canContinue
    }
    private var petName: String { settings.config.pet.name }

    var body: some View {
        VStack(spacing: 0) {
            header
            if step == .aboutYou {
                content
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        // The agent, screen and pet steps have a lot to show, so their pet is the small avatar beside each message.
                        if step == .welcome || step == .ready { PetAvatar(size: 120).frame(maxWidth: .infinity).padding(.bottom, 24) }
                        content
                    }
                    .frame(maxWidth: 700)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                }
            }
            Divider()
            footer
        }
        .frame(width: 900, height: 640)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // The step views. A step that a later issue adds gets its case here.
    @ViewBuilder private var content: some View {
        switch step {
        case .welcome: welcome
        case .agent: OnboardingAgentStep(model: model.agent, openSettings: model.openSettings)
        case .apps: OnboardingAppsStep(model: model)
        case .screen: ScreenStepView(model: model.screen)
        case .pet: petStep
        case .ready: ready
        case .voice: OnboardingVoiceStep(model: model, models: model.voiceModels)
        case .aboutYou: AboutYouView(model: model)
        case .openAtLogin: OnboardingLoginStep(model: model.login)
        }
    }

    private var header: some View {
        ZStack {
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    ForEach(OnboardingStep.allCases, id: \.self) { dot in
                        Capsule()
                            .fill(dot == step ? Color.accentColor : Color.primary.opacity(dot.number < step.number ? 0.35 : 0.15))
                            .frame(width: dot == step ? 22 : 7, height: 7)
                    }
                }
                Text(step.indicator).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(step.indicator)
            .accessibilityIdentifier("onboarding.indicator")
            HStack {
                Spacer().frame(width: 76)
                Label("IronPet", systemImage: "pawprint.fill").labelStyle(.titleAndIcon).font(.system(size: 14, weight: .semibold))
                Spacer()
            }
        }
        .padding(.top, 13)
        .frame(height: 52, alignment: .top)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Hi, I'm **\(petName)**, your desktop pet!") }
            PetBubble(avatar: false) {
                Text("I live on your desktop and help with your day: I read your mail and calendar when you let me, remember what you're working on, and nudge you before things slip.")
            }
            PetBubble(avatar: false) { Text("Setup takes about 3 minutes, and you can skip anything.") }
            Button("Let's set up") { model.next() }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("onboarding.start")
                .padding(.leading, 40)
        }
    }

    private var petStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Last fun part. Pick your companion. I'll look like this on your desktop and in chat.") }
            OnboardingPetStep(model: model.pet).padding(.leading, 40)
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text(model.flow.summary.isEmpty ? "All set!" : "All set! Here's what we picked.") }
            if !model.flow.summary.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(model.flow.summary.enumerated()), id: \.element.step) { offset, row in
                        if offset > 0 { Divider() }
                        SummaryRowView(row: row, detail: readyDetail(row), done: isDone(row)) { page in model.openSettings(page) }
                    }
                }
                .cardBackground()
                .padding(.leading, 40)
            }
            if let keys = Shortcut.display(settings.config.hotkeys.chat) {
                HStack(spacing: 8) {
                    Image(systemName: "keyboard").foregroundStyle(.secondary)
                    Text("Open chat with me from anywhere")
                    Spacer()
                    ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                        Text(String(key)).font(.system(size: 12)).frame(minWidth: 22).padding(.vertical, 3).padding(.horizontal, 4)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .cardBackground()
                .padding(.leading, 40)
                .accessibilityIdentifier("onboarding.shortcut")
            }
        }
    }

    /// The stored answer, with the live download state added to the Voice row.
    private func readyDetail(_ row: OnboardingFlow.SummaryRow) -> String? {
        guard row.step == .voice, let detail = row.detail else { return row.detail }
        return OnboardingVoice.readyDetail(answer: detail, status: voiceModels.onboardingStatus)
    }

    /// A row gets its check once its choice is in place. On-device voice is not until both models are on disk.
    private func isDone(_ row: OnboardingFlow.SummaryRow) -> Bool {
        !(row.step == .voice && row.detail == OnboardingVoice.onDeviceAnswer && voiceModels.onboardingStatus != .ready)
    }

    @ViewBuilder private var aboutYouFooter: some View {
        if model.aboutYou.question == nil {
            Button("Not now") { model.skipAboutYou() }.accessibilityIdentifier("onboarding.skip")
            Button("Continue") { model.confirmAboutYou() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("onboarding.next")
        } else {
            Button { model.skipAboutYou() } label: { Label("Skip questions", systemImage: "forward.end") }
                .accessibilityIdentifier("onboarding.skip")
            if model.aboutYou.question?.multiple == true || model.draftCount > 0 {
                Button(model.draftCount > 0 ? "Continue · \(model.draftCount) picked" : "Continue") { model.submitDraft() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.draftCount == 0)
                    .accessibilityIdentifier("onboarding.next")
            }
        }
    }

    private var footer: some View {
        HStack {
            if step == .welcome {
                Text("Your chats and notes stay on this Mac in ~/.ironpet.").font(.caption).foregroundStyle(.tertiary)
            } else if model.flow.canGoBack {
                Button { model.back() } label: { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityIdentifier("onboarding.back")
            }
            Spacer()
            switch step {
            case .welcome:
                Button("Not now") { model.finish() }.accessibilityIdentifier("onboarding.notNow")
            case .ready:
                Button("Start") { model.finish() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("onboarding.finish")
            case .voice:
                OnboardingVoiceFooter(model: model)
            case .aboutYou:
                aboutYouFooter
            case .screen:
                Button("Skip") { model.skip() }.accessibilityIdentifier("onboarding.skip")
                ScreenPrimaryButton(model: model.screen)
            default:
                if model.flow.canSkip { Button(step == .pet ? "Not now" : step == .apps ? "Skip apps" : "Skip") { model.skip() }.accessibilityIdentifier("onboarding.skip") }
                Button("Continue") { model.advance() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!canContinue || (step == .agent && model.agent.isDetecting))
                    .accessibilityIdentifier("onboarding.next")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 64)
    }
}

/// "Turn on" while screen memory is chosen, "Continue" otherwise. During the permission walk it is disabled until every
/// permission is granted, and the step then moves on by itself.
private struct ScreenPrimaryButton: View {
    @ObservedObject var model: ScreenStepModel

    var body: some View {
        Button(model.choices.remember && !model.isWalking ? "Turn on" : "Continue") { model.confirm() }
            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            .disabled(model.isWalking)
            .accessibilityIdentifier("onboarding.next")
    }
}

/// One message from the pet, on the left. Only the first of a run carries the avatar.
struct PetBubble<Content: View>: View {
    var avatar = true
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            if avatar { PetAvatar(size: 30).overlay(Circle().stroke(Color.accentColor.opacity(0.35), lineWidth: 1.5)) } else { Color.clear.frame(width: 30, height: 30) }
            content
                .font(.system(size: 13.5))
                .padding(.horizontal, 13).padding(.vertical, 9)
                .background(Color.primary.opacity(0.07), in: UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 5, bottomTrailingRadius: 16, topTrailingRadius: 16))
                .frame(maxWidth: 560, alignment: .leading)
        }
    }
}

private struct SummaryRowView: View {
    let row: OnboardingFlow.SummaryRow
    let detail: String?
    let done: Bool
    let openSettings: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(row.step.title).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            if let detail {
                Text(detail)
                Spacer()
                Image(systemName: done ? "checkmark" : "arrow.down.circle").foregroundStyle(done ? Color.green : .secondary)
            } else {
                Text("Skipped").foregroundStyle(.tertiary)
                Spacer()
                if let page = row.settingsPage {
                    Button("Set up in Settings") { openSettings(page) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("onboarding.settings.\(row.step.rawValue)")
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

extension View {
    func cardBackground() -> some View {
        background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }
}
