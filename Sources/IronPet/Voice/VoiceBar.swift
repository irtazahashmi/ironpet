import IronPetCore
import IronPetKit
import SwiftUI

/// The content of the composer field while a voice note is recording or being transcribed, or while voice mode runs: a live waveform
/// across the full width and the elapsed time. Cancel and stop sit outside the field, see `VoiceCancelButton` and `VoiceStopButton`.
struct VoiceBar: View {
    let levels: LevelBuffer
    let transcribing: Bool
    let startedAt: Date?
    /// A voice note is cut off at its limit, so the time shows it. Voice mode has none.
    let limit: TimeInterval?
    var label = "voice note"
    /// The microphone is still opening: no sound yet, so no timer.
    var opening = false

    /// The idle field is `GlassCircleButtonStyle.size` tall including its 4 pt padding, so the bar fits inside it and the composer does not grow.
    private static let contentHeight = GlassCircleButtonStyle.size - 8

    var body: some View {
        HStack(spacing: 10) {
            VoiceWaveform(levels: levels, paused: transcribing || opening)
                .frame(height: Self.contentHeight)
                .frame(maxWidth: .infinity)
                .opacity(transcribing || opening ? 0.3 : 1)
                .animation(.easeOut(duration: 0.2), value: transcribing || opening)
            if let caption = VoiceStatus.caption(opening: opening, transcribing: transcribing) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(caption).scaledFont(12).foregroundStyle(.secondary)
                }
                .transition(.opacity)
            } else {
                ElapsedTime(since: startedAt, limit: limit)
            }
        }
        .padding(.horizontal, 6)
        .frame(minHeight: Self.contentHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(VoiceStatus.accessibilityLabel(opening: opening, transcribing: transcribing, label: label))
    }
}

/// The words the recording bar and the dictation pill show before there is a timer.
enum VoiceStatus {
    /// "Opening microphone…" or "Transcribing…", or nil while recording.
    static func caption(opening: Bool, transcribing: Bool) -> String? {
        if opening { return "Opening microphone…" }
        return transcribing ? "Transcribing…" : nil
    }

    static func accessibilityLabel(opening: Bool, transcribing: Bool, label: String) -> String {
        if opening { return "Opening the microphone" }
        return transcribing ? "Transcribing \(label)" : "Recording \(label)"
    }
}

extension VoiceBar {
    init(voice: VoiceController) {
        self.init(levels: voice.levels, transcribing: voice.phase == .transcribing, startedAt: voice.startedAt, limit: VoiceController.maxDuration,
                  opening: voice.phase == .opening)
    }
}

/// Cancel, left of the field, the same size as the idle composer's attach button.
struct VoiceCancelButton: View {
    let help: String
    var label = "Cancel"
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: SharedSymbols.deny) }
            .buttonStyle(GlassCircleButtonStyle())
            .help(help)
            .accessibilityLabel(label)
    }
}

/// Stop, right of the field, the same size as the idle composer's mic button. While transcribing it stays in the layout
/// but is invisible, so the field does not change width.
struct VoiceStopButton: View {
    let transcribing: Bool
    let help: String
    var label = "Stop"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: SharedSymbols.stop)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: GlassCircleButtonStyle.size, height: GlassCircleButtonStyle.size)
                .background(Color.red, in: Circle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .help(help)
        .accessibilityLabel(label)
        .opacity(transcribing ? 0 : 1)
        .allowsHitTesting(!transcribing)
        .accessibilityHidden(transcribing)
    }
}

/// `0:07 / 5:00`. The limit is shown because a note is cut off there instead of being split. Without a limit only `0:07` shows.
private struct ElapsedTime: View {
    let since: Date?
    let limit: TimeInterval?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let seconds = Int(max(0, context.date.timeIntervalSince(since ?? context.date)))
            HStack(spacing: 3) {
                Text(Self.format(seconds)).foregroundStyle(.primary)
                if let limit { Text("/ \(Self.format(Int(limit)))").foregroundStyle(.tertiary) }
            }
            .scaledFont(12, design: .monospaced)
            .monospacedDigit()
            .help(limit.map { "A voice note is cut off at \(Int($0) / 60) minutes" } ?? "")
        }
    }

    static func format(_ seconds: Int) -> String { VoiceClock.format(seconds) }
}

/// The field while voice mode runs in the open chat: the voice note bar, fed by the recorder. Waiting for the reply looks like listening.
/// The recorder is its own `ObservableObject`, which `ChatView` does not observe, so the views that read it hold it here.
struct RecorderVoiceBar: View {
    @ObservedObject var recorder: SpokenMessageRecorder

    var body: some View {
        VoiceBar(levels: recorder.levels, transcribing: recorder.state == .transcribing, startedAt: recorder.startedAt, limit: nil,
                 label: "voice mode", opening: recorder.state == .opening)
            .accessibilityIdentifier("voice-mode-bar")
    }
}

/// The red stop right of the field while voice mode runs: the voice shortcut. It sends what was said so far, and with nothing said it ends voice mode.
struct VoiceModeStopButton: View {
    @ObservedObject var recorder: SpokenMessageRecorder
    let session: ChatViewModel

    var body: some View {
        VoiceStopButton(transcribing: recorder.state == .transcribing,
                        help: recorder.state == .opening ? "Cancel" : "Send what you said",
                        label: recorder.state == .opening ? "Cancel" : "Send what you said",
                        action: session.pressSpoken)
    }
}
