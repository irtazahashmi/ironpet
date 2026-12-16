import IronPetKit
import SwiftUI

@main
struct IronPetWatchApp: App {
    @State private var connection: WatchConnectionModel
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
            LaunchView(state: connection.launchState)
                .task {
                    await connection.connect()
                }
        }
    }
}

struct LaunchView: View {
    let state: WatchLaunchState

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "pawprint.fill").font(.title2).foregroundStyle(.tint)
            Text(state.title).font(.headline).accessibilityIdentifier("watch-launch-title")
            Text(state.detail).font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
        }
        .padding()
    }
}
