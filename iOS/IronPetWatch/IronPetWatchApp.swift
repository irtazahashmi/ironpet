import IronPetKit
import SwiftUI

@main
struct IronPetWatchApp: App {
    var body: some Scene {
        WindowGroup {
            LaunchView(state: WatchLaunchState.resolve(token: nil))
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
