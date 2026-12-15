import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The Lock Screen and Dynamic Island view of a room recording: a timer that runs by itself and a Stop button.
struct MeetingRecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MeetingRecordingAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "record.circle").font(.title2).foregroundStyle(.red)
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
                    Label { Text(context.state.phase.title) } icon: { Image(systemName: "record.circle") }.foregroundStyle(.red)
                }
                DynamicIslandExpandedRegion(.trailing) { if context.state.phase == .recording { timer(context).font(.title3) } }
                DynamicIslandExpandedRegion(.bottom) { stop(context) }
            } compactLeading: {
                Image(systemName: "record.circle").foregroundStyle(.red)
            } compactTrailing: {
                if context.state.phase == .recording { timer(context).frame(width: 52) }
            } minimal: {
                Image(systemName: "record.circle").foregroundStyle(.red)
            }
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
