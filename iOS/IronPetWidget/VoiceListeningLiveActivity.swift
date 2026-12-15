import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The Lock Screen and Dynamic Island view of voice mode: that IronPet is listening, and a Stop button.
struct VoiceListeningLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoiceListeningAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "waveform").font(.title2).foregroundStyle(.tint)
                Text(title(context.state)).font(.headline)
                Spacer()
                stop(context)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Label(title(context.state), systemImage: "waveform") }
                DynamicIslandExpandedRegion(.bottom) { stop(context) }
            } compactLeading: {
                Image(systemName: "waveform")
            } compactTrailing: {
                EmptyView()
            } minimal: {
                Image(systemName: "waveform")
            }
        }
    }

    private func title(_ state: VoiceListeningAttributes.ContentState) -> LocalizedStringKey {
        state.connecting ? "Connecting to your Mac" : "IronPet is listening"
    }

    @ViewBuilder
    private func stop(_ context: ActivityViewContext<VoiceListeningAttributes>) -> some View {
        if context.state.listening {
            Button(intent: StopVoiceModeIntent()) { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(.borderedProminent)
        }
    }
}
