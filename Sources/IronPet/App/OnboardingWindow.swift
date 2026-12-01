import AppKit
import IronPetCore
import SwiftUI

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

    /// `onFinish` runs once, when the user presses Not now or Start. `openSettings` gets a Settings page tag.
    init(openSettings: @escaping (String) -> Void, voiceKey: VoiceKey, previewVoice: @escaping (String) async throws -> Void, onFinish: @escaping () -> Void) {
        let store = OnboardingStore()
        model = OnboardingModel(flow: OnboardingFlow(progress: store.load() ?? OnboardingProgress()), store: store, openSettings: openSettings,
                                voiceKey: voiceKey, previewVoice: previewVoice)
        self.onFinish = onFinish
        super.init()
        model.onFinish = { [weak self] in self?.finish() }
    }

    func show() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: OnboardingView(model: model)))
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
    let openSettings: (String) -> Void
    var onFinish: () -> Void = {}
    private let store: OnboardingStore

    // The Voice step. See OnboardingVoiceStep.swift for the actions.
    let voiceModels: OnDeviceVoiceModels
    let voiceKey: VoiceKey
    let previewVoice: (String) async throws -> Void
    var voiceCheck = VoiceAPICheck()
    /// The card the user has highlighted and not confirmed yet.
    @Published var voiceSelection: VoiceChoice?
    @Published var apiURL = ""
    @Published var apiKey = ""
    @Published var apiChecking = false
    @Published var apiError: String?
    @Published var tryingVoice = false
    @Published var tryError: String?
    /// The voice settings from before the user chose on-device, put back by Not now.
    var voiceBeforeChoice: Config.Voice?

    init(flow: OnboardingFlow, store: OnboardingStore, openSettings: @escaping (String) -> Void,
         voiceModels: OnDeviceVoiceModels? = nil, voiceKey: VoiceKey = .unsupported,
         previewVoice: @escaping (String) async throws -> Void = { _ in }) {
        self.flow = flow
        self.store = store
        self.openSettings = openSettings
        self.voiceModels = voiceModels ?? .shared
        self.voiceKey = voiceKey
        self.previewVoice = previewVoice
        voiceSelection = Self.confirmedVoice(flow)
        if voiceSelection == .api { apiURL = SettingsAPI.live.config.voice.baseUrl }
    }

    func next() { flow.next(); save() }
    func back() { flow.back(); save() }
    func skip() { flow.skip(); save() }
    /// Records the current step's answer for the ready screen.
    func answer(_ text: String) { flow.answer(text); save() }

    /// Not now and Start. The flow is saved as finished so it never opens again.
    func finish() {
        flow.finish()
        save()
        onFinish()
    }

    func save() { store.save(flow.progress) }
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
    private var petName: String { settings.config.pet.name }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    PetAvatar(size: 120).frame(maxWidth: .infinity).padding(.bottom, 24)
                    content
                }
                .frame(maxWidth: 700)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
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
        case .ready: ready
        case .voice: OnboardingVoiceStep(model: model, models: model.voiceModels)
        case .agent, .apps, .screen, .aboutYou, .pet: EmptyView()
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
            default:
                if model.flow.canSkip { Button("Skip") { model.skip() }.accessibilityIdentifier("onboarding.skip") }
                Button("Continue") { model.next() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("onboarding.next")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 64)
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
