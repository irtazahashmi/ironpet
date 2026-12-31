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
            // The phone's own data starts empty too, and a build that still holds an old agent's keys loses them.
            for key in [StandaloneSettings.petKey, StandaloneSettings.petNameKey, LegacyAgentCleanup.doneKey, LegacySpeechCleanup.doneKey] { UserDefaults.standard.removeObject(forKey: key) }
            StandaloneAgentModel.removeFiles()
        }
        #endif
        // The requests to forget this phone that a removed Mac had not answered are not kept any more.
        store.removeLegacyForgets()
        // Keys and choices of the agent that used to run on the phone go once, whatever the pairing is.
        LegacyAgentCleanup.run()
        // The speech models and the voice key of the phone's own voice go the same way.
        LegacySpeechCleanup.run()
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
            if ProcessInfo.processInfo.arguments.contains("--preview-server") {
                ServerSectionPreview().preferredColorScheme(Self.forcedScheme)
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
    /// The phone's data, its sync and its voice. One for the app, so the phone's sessions and data are the same behind every tab.
    let phone: PhoneCore
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, phone: PhoneCore) {
        self.model = model
        self.phone = phone
    }

    /// What a phase shows. A phone with no server shows the pairing screen and nothing else. Only the demo gets the sample Mac's live-read tabs.
    enum Tabs: Equatable { case pairing, app, demo }

    static func tabs(for phase: AppModel.Phase) -> Tabs {
        switch phase {
        case .unpaired: .pairing
        case .paired: .app
        case .demo: .demo
        }
    }

    var body: some View {
        Group {
            switch Self.tabs(for: model.phase) {
            case .pairing:
                UnpairedView(app: model)
                    .sheet(item: Binding(get: { model.problem }, set: { model.problem = $0 })) { problem in
                        ProblemSheet(problem: problem) { model.problem = nil }
                    }
            case .app:
                // A new token means a new Mac connection, so the identity follows the token. A Mac found at a new address
                // (`MacRediscoverer`) also gets a new connection, because the live screens hold the client they were built with.
                if let device = model.device {
                    AppTabs(model: model, phone: phone, pairing: device)
                        .id("\(device.token)|\(device.endpoint.baseURL.absoluteString)")
                }
            case .demo:
                if let demo = model.demo { DemoTabs(model: model, demo: demo).id(demo.host) }
            }
        }
        // The phone sends its edits to its server and pulls what changed there: when the app opens and each time it comes back to the
        // front. A run also happens every 60 s and shortly after each edit. The demo's sample Mac syncs nothing.
        // The tool channels follow the same rule, so a Mac reaches the phone's tools only while the app is in front.
        .onAppear { phone.sync.start(); phone.toolLinks.start() }
        .onDisappear { phone.sync.stop(); phone.toolLinks.stop() }
        // A server paired or removed in Settings, or a token renewed, starts the next run against it with its own queue.
        .onChange(of: model.server) { _, server in
            phone.sync.followPairing()
            phone.toolLinks.follow(server.map { [$0] } ?? [])
            phone.sync.syncNow()
        }
        .onChange(of: scenePhase) { _, next in
            switch next {
            case .active: phone.sync.start(); phone.toolLinks.start()
            case .background:
                phone.sync.stop(); phone.toolLinks.stop()
                BackgroundFlush.application.flush()
            default: break
            }
        }
    }
}
