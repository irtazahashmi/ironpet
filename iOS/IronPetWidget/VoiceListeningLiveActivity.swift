import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The Lock Screen and Dynamic Island view of voice mode: its state, a level meter while it hears you, and a Stop button.
struct VoiceListeningLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoiceListeningAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "waveform").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.phase.title).font(.headline)
                    detail(context.state)
                }
                Spacer()
                stop(context)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Label { Text(context.state.phase.title) } icon: { Image(systemName: "waveform") } }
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

    /// The level meter while hearing, the reply preview while replying, the reason after stopped or failed.
    @ViewBuilder
    private func detail(_ state: VoiceListeningAttributes.ContentState) -> some View {
        if state.phase == .hearing {
            LevelMeter(level: state.level, steps: 5)
        } else if let detail = state.detail {
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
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

/// A row of bars that fill with the loudness step.
struct LevelMeter: View {
    let level: Int
    let steps: Int

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<steps, id: \.self) { step in
                Capsule().fill(step < level ? Color.accentColor : Color.secondary.opacity(0.3)).frame(width: 14, height: 5)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Input level")
        .accessibilityValue("\(level) of \(steps)")
    }
}
