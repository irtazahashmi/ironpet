import IronPetCore
import IronPetKit
import SwiftUI

/// The content of the composer field while voice mode runs and the chat is open: a level meter, the state ("Listening…", "Got it…",
/// "Waiting for the reply…") and the last thing heard. The red End capsule is the field's own capsule, see `ChatView`.
struct VoiceModeBar: View {
    @ObservedObject var recorder: SpokenMessageRecorder
    /// Room at the trailing edge for the capsule that sits over the field.
    var trailingInset: CGFloat

    /// Same height as `VoiceBar`, so the composer does not grow when voice mode starts.
    private static let contentHeight = GlassCircleButtonStyle.size - 8

    var body: some View {
        HStack(spacing: 10) {
            VoiceLevelMeter(levels: recorder.levels)
                .frame(width: 26, height: 18)
            Text(recorder.state.title)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(.primary)
                .lineLimit(1)
            if let heard = recorder.heard {
                Text(heard)
                    .scaledFont(12)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, trailingInset)
        .frame(minHeight: Self.contentHeight)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Voice mode: \(recorder.state.title)")
        .accessibilityIdentifier("voice-mode-bar")
    }
}
