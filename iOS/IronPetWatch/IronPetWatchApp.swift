import IronPetKit
import SwiftUI

@main
struct IronPetWatchApp: App {
    @State private var connection: WatchConnectionModel
    @State private var pendingLaunchAction: WatchLaunchAction?
    private let receiver: WatchConnectivityReceiver

    init() {
        let model = WatchConnectionModel(store: WatchKeychainStore())
        _connection = State(initialValue: model)
        let receiver = WatchConnectivityReceiver { message in
            let stored = model.receiveHandoff(message)
            if stored {
                Task { await model.connect() }
            }
            return stored
        }
        self.receiver = receiver
        receiver.start()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if connection.launchState == .paired, let payload = connection.payload {
                    PairedWatchVoiceRoot(payload: payload, pendingLaunchAction: $pendingLaunchAction)
                } else {
                    LaunchView(state: connection.launchState, pendingLaunchAction: $pendingLaunchAction)
                }
            }
            .onOpenURL { url in
                if let action = WatchComplicationRoute.action(for: url) {
                    pendingLaunchAction = action
                }
            }
            .task {
                await connection.connect()
            }
        }
    }
}

private struct PairedWatchVoiceRoot: View {
    @State private var audioEngine: WatchAudioEngine
    @State private var session: WatchVoiceSession
    @Binding var pendingLaunchAction: WatchLaunchAction?

    init(payload: WatchPairingPayload, pendingLaunchAction: Binding<WatchLaunchAction?>) {
        let engine = WatchAudioEngine()
        let client = IronPetClient(endpoint: payload.endpoint, token: payload.token)
        _audioEngine = State(initialValue: engine)
        _session = State(initialValue: WatchVoiceSession(client: client, audio: engine))
        _pendingLaunchAction = pendingLaunchAction
    }

    var body: some View {
        WatchVoiceView(session: session, audioEngine: audioEngine)
            .onChange(of: pendingLaunchAction) { _, action in
                guard action == .startListening else { return }
                pendingLaunchAction = nil
                Task { await startListeningFromComplication() }
            }
            .task {
                guard pendingLaunchAction == .startListening else { return }
                pendingLaunchAction = nil
                await startListeningFromComplication()
            }
    }

    private func startListeningFromComplication() async {
        await session.prepareSession()
        await session.startListening()
        try? await audioEngine.startRecording { frame in
            Task { @MainActor in
                await session.sendAudioFrame(frame)
            }
        }
    }
}

struct LaunchView: View {
    let state: WatchLaunchState
    @Binding var pendingLaunchAction: WatchLaunchAction?

    var body: some View {
        VStack(spacing: 6) {
            if pendingLaunchAction == .startListening {
                Image(systemName: SharedSymbols.microphoneActive)
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text("Listening")
                    .font(.headline)
                    .accessibilityIdentifier("watch-listening-title")
                Text(state.detail)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: SharedSymbols.pet)
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text(state.title)
                    .font(.headline)
                    .accessibilityIdentifier("watch-launch-title")
                Text(state.detail)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}
