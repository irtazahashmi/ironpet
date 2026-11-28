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
                Text("IronPet is listening").font(.headline)
                Spacer()
                stop(context)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Label("Listening", systemImage: "waveform") }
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

    @ViewBuilder
    private func stop(_ context: ActivityViewContext<VoiceListeningAttributes>) -> some View {
        if context.state.listening {
            Button(intent: StopVoiceModeIntent()) { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(.borderedProminent)
        }
    }
}
