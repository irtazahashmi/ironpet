import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The Lock Screen and Dynamic Island view of a room recording: a timer that runs by itself and a Stop button.
struct MeetingRecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MeetingRecordingAttributes.self) { context in
            HStack(spacing: 12) {
                symbol(context.state.phase).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.phase.title).font(.headline)
                    if context.state.phase == .recording {
                        timer(context)
                        LevelMeter(level: context.state.level, steps: 5)
                    } else if let detail = context.state.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                stop(context)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label { Text(context.state.phase.title) } icon: { symbol(context.state.phase) }
                }
                DynamicIslandExpandedRegion(.trailing) { if context.state.phase == .recording { timer(context).font(.title3) } }
                DynamicIslandExpandedRegion(.bottom) { stop(context) }
            } compactLeading: {
                symbol(context.state.phase)
            } compactTrailing: {
                if context.state.phase == .recording { timer(context).frame(width: 52) }
            } minimal: {
                symbol(context.state.phase)
            }
        }
    }

    /// Red only while the microphone records, so a stopped recording never shows the recording dot.
    @ViewBuilder
    private func symbol(_ phase: MeetingPhase) -> some View {
        switch phase.tone {
        case .recording: Image(systemName: phase.symbol).foregroundStyle(.red)
        case .problem: Image(systemName: phase.symbol).foregroundStyle(.orange)
        case .done: Image(systemName: phase.symbol).foregroundStyle(.green)
        case .working: Image(systemName: phase.symbol)
        }
    }

    private func timer(_ context: ActivityViewContext<MeetingRecordingAttributes>) -> some View {
        Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
            .monospacedDigit()
            .accessibilityIdentifier("recording-activity-timer")
    }

    @ViewBuilder
    private func stop(_ context: ActivityViewContext<MeetingRecordingAttributes>) -> some View {
        if context.state.recording {
            Button(intent: StopMeetingRecordingIntent()) { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(.borderedProminent).tint(.red)
        }
    }
}
