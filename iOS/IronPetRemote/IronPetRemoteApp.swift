import IronPetKit
import SwiftUI

@main
struct IronPetRemoteApp: App {
    @State private var model: AppModel
    /// Made here and not in `RootView`, so a request that starts the app in the background finds the phone's recorder with no view.
    @State private var phone: PhoneCore

    init() {
        // Off unless the launch argument `-mainThreadProbe <file>` is set. scripts/main_thread_bench.py passes it.
        MainThreadProbe.startIfRequested(defaults: .standard)
        let store = KeychainCredentialStore()
        #if DEBUG
        // UI tests start from an unpaired app.
        if ProcessInfo.processInfo.arguments.contains("--reset-credentials") {
            store.deleteAll()
            FileOutboxStore.removeAll()
            // Older builds kept the voice button mode between launches. Drop the saved value.
            UserDefaults.standard.removeObject(forKey: LegacyVoiceButton.defaultsKey)
            // The phone's own setup, data and keys start empty too.
            for key in [StandaloneSettings.routingKey, StandaloneSettings.progressKey, StandaloneSettings.answersKey, StandaloneSettings.petKey, StandaloneSettings.petNameKey] { UserDefaults.standard.removeObject(forKey: key) }
            for provider in AgentProvider.allCases { KeychainAgentKeyStore().removeKey(for: provider) }
            UserDefaults.standard.removeObject(forKey: PhoneVoiceSettingsStore.key)
            StandaloneAgentModel.removeFiles()
            for key in [PhoneAgentSettings.providerKey, PhoneAgentSettings.modelKey, StandaloneSettings.phoneAgentKey] { UserDefaults.standard.removeObject(forKey: key) }
        }
        #endif
        let model = AppModel(store: store)
        let phone = PhoneCore(model: model)
        _model = State(initialValue: model)
        _phone = State(initialValue: phone)
        // A recording activity from an earlier process would show a recording that is gone. This runs before any `start`.
        RecordingActivity.endLeftovers()
        // The Action button can start a recording in the background, with no tabs. The recorder is the phone's own, whether a Mac is
        // paired or not. The closure holds the model and the phone, so it works before any view exists.
        RecordingLaunch.shared.installFallback(isDemo: { model.phase == .demo }, phone: { phone.agent.meetingsModel.recorder })
        // The control in Control Center runs `SetRoomRecordingIntent` from `IronPetIntents` here, in the app.
        if #available(iOS 18.0, *) { RecordingLaunch.shared.installControlHandler() }
        // The Action button can start the app in the background, where no view exists. The launch code reads the pairing itself.
        VoiceLaunch.shared.credentials = { store.load() }
    }

    /// UI tests launch in dark mode with `--force-dark`, because the simulator's own appearance switch does not apply on every runner.
    private static var forcedScheme: ColorScheme? {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--force-dark") ? .dark : nil
        #else
        nil
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--preview-devices") {
                DevicesPreview().preferredColorScheme(Self.forcedScheme)
            } else if ProcessInfo.processInfo.arguments.contains("--preview-sessions") {
                SessionsPreview().preferredColorScheme(Self.forcedScheme)
            } else {
                RootView(model: model, phone: phone).preferredColorScheme(Self.forcedScheme)
            }
            #else
            RootView(model: model, phone: phone).preferredColorScheme(Self.forcedScheme)
            #endif
        }
    }
}

struct RootView: View {
    let model: AppModel
    /// The agent on the phone, its sync and its voice. One for the app, so the phone's sessions and data are the same behind every tab.
    let phone: PhoneCore
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, phone: PhoneCore) {
        self.model = model
        self.phone = phone
    }

    /// The tabs a phase shows. Only the demo gets the sample Mac's live-read tabs: a paired or an unpaired phone shows `AppTabs`.
    enum Tabs: Equatable { case app, demo }

    static func tabs(for phase: AppModel.Phase) -> Tabs {
        switch phase {
        case .unpaired, .paired: .app
        case .demo: .demo
        }
    }

    var body: some View {
        Group {
            switch Self.tabs(for: model.phase) {
            case .app:
                // The same tabs paired or not. The Mac's live screens join them while a Mac is paired. A new token means a new Mac
                // connection, so the identity follows the token. A Mac found at a new address (`MacRediscoverer`) also gets a new
                // connection, because the live screens hold the client they were built with.
                AppTabs(model: model, phone: phone, pairing: model.device)
                    .id("\(model.device?.token ?? "")|\(model.device?.endpoint.baseURL.absoluteString ?? "")")
                    .sheet(item: Binding(get: { model.problem }, set: { model.problem = $0 })) { problem in
                        ProblemSheet(problem: problem) { model.problem = nil }
                    }
            case .demo:
                if let demo = model.demo { DemoTabs(model: model, demo: demo).id(demo.host) }
            }
        }
        // The phone syncs its data with each paired Mac: when the app opens and each time it comes back to the front. The loop also runs
        // every 60 s and shortly after each change made on the phone. The demo's sample Mac syncs nothing.
        // The tool channels follow the same rule, so a Mac reaches the phone's tools only while the app is in front.
        .onAppear {
            phone.sync.start(); phone.toolLinks.start()
            // A launch in the background for the Action button shows the view too. The model load (CoreML compile) would run beside the
            // intent before its Live Activity shows, and the system ends the process (#964). The change to .active loads them later.
            if scenePhase == .active { phone.voice.warmModels() }
        }
        .onDisappear { phone.sync.stop(); phone.toolLinks.stop() }
        // A Mac paired or removed in Settings, or a token renewed, gets its loop started or stopped here.
        .onChange(of: model.syncDevices) { _, devices in phone.sync.follow(devices); phone.toolLinks.follow(model.server.map { [$0] } ?? []) }
        .onChange(of: scenePhase) { _, next in
            phone.voice.sceneChanged("\(next)")
            switch next {
            case .active: phone.sync.start(); phone.toolLinks.start(); phone.voice.warmModels()
            case .background:
                phone.sync.stop(); phone.toolLinks.stop()
                BackgroundFlush.application.flush()
            default: break
            }
        }
    }
}
