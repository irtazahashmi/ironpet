import SwiftUI
import IronPetKit

/// The microphone button of the composer. A tap starts a recording, a second tap ends it and the text lands in the composer.
struct MicButton: View {
    let voice: VoiceModel
    /// Set when the button is the shared voice button: VoiceOver then offers the switch to the other mode.
    var onSwitch: (() -> Void)?

    var body: some View {
        Button { Task { await voice.micTapped() } } label: {
            switch voice.state {
            case .idle:
                Image(systemName: voice.speaking ? "speaker.slash.fill" : SharedSymbols.microphoneActive).glassCircle()
            case .recording:
                Image(systemName: SharedSymbols.stop)
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                    .frame(width: GlassCircleButtonStyle.size, height: GlassCircleButtonStyle.size)
                    .tintedCircle(.red)
            case .transcribing:
                ProgressView().frame(width: GlassCircleButtonStyle.size, height: GlassCircleButtonStyle.size).glassCircle()
            }
        }
        .buttonStyle(.plain)
        .disabled(voice.state == .transcribing)
        .accessibilityLabel(voice.state == .recording ? "Stop recording" : "Dictate")
        .accessibilityIdentifier("mic-button")
        .switchAction(VoiceButtonMode.dictate, onSwitch)
    }
}

/// Starts voice mode: the phone listens, ends the message itself after a pause and sends it to the primary chat. While it listens
/// the same button ends voice mode and sends nothing.
struct VoiceModeButton: View {
    let voice: VoiceModel
    var onSwitch: (() -> Void)?

    var body: some View {
        Button { Task { await voice.voiceModeTapped() } } label: {
            if voice.voiceModeOn {
                Image(systemName: SharedSymbols.stop)
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                    .frame(width: GlassCircleButtonStyle.size, height: GlassCircleButtonStyle.size)
                    .tintedCircle(.red)
            } else {
                Image(systemName: "waveform").glassCircle()
            }
        }
        .buttonStyle(.plain)
        .disabled(!voice.voiceModeOn && voice.state != .idle)
        .accessibilityLabel(voice.voiceModeOn ? "End voice mode" : "Voice mode")
        .accessibilityIdentifier("voice-mode-button")
        .switchAction(VoiceButtonMode.voiceMode, onSwitch)
    }
}

private extension View {
    /// Adds the VoiceOver action "Switch to ..." for the mode this button is not, unless the button is not the shared one.
    @ViewBuilder
    func switchAction(_ mode: VoiceButtonMode, _ action: (() -> Void)?) -> some View {
        if let action { accessibilityAction(named: Text(mode.switchActionName), action) } else { self }
    }
}

/// The one voice button of the composer: Dictate or Voice mode. A tap does what it shows, a horizontal swipe switches it, and the last
/// shown mode is kept on this phone. While a recording or voice mode runs it shows the red stop button and a swipe does nothing.
struct VoiceButton: View {
    let voice: VoiceModel
    @AppStorage(VoiceButtonMode.defaultsKey) private var stored = VoiceButtonMode.dictate.rawValue
    /// 1 when the last swipe went left (the new button comes in from the right), -1 when it went right.
    @State private var direction: CGFloat = 1
    @State private var switches = 0

    private var mode: VoiceButtonMode { VoiceButtonMode(rawValue: stored) ?? .dictate }
    private var busy: Bool { voice.state != .idle || voice.voiceModeOn }

    var body: some View {
        ZStack {
            switch mode {
            case .dictate:
                MicButton(voice: voice, onSwitch: { switchMode(towardsLeft: true) }).transition(slide)
            case .voiceMode:
                VoiceModeButton(voice: voice, onSwitch: { switchMode(towardsLeft: true) }).transition(slide)
            }
        }
        .frame(width: GlassCircleButtonStyle.size, height: GlassCircleButtonStyle.size)
        .clipped()
        // A view with a gesture becomes one accessibility element that hides its children, and the buttons keep their own labels and identifiers.
        .accessibilityElement(children: .contain)
        // High priority, so a swipe that starts on the button does not also tap it and start a recording. A tap moves under 14 pt and still reaches the button.
        .highPriorityGesture(DragGesture(minimumDistance: 14).onEnded { drag in
            guard abs(drag.translation.width) > abs(drag.translation.height) * 1.5 else { return }
            switchMode(towardsLeft: drag.translation.width < 0)
        })
        .sensoryFeedback(.impact(weight: .light), trigger: switches)
    }

    private var slide: AnyTransition {
        .asymmetric(insertion: .offset(x: direction * GlassCircleButtonStyle.size).combined(with: .opacity),
                    removal: .offset(x: -direction * GlassCircleButtonStyle.size).combined(with: .opacity))
    }

    private func switchMode(towardsLeft: Bool) {
        let next = mode.switched(busy: busy)
        guard next != mode else { return }
        direction = towardsLeft ? 1 : -1
        withAnimation(.easeOut(duration: 0.18)) { stored = next.rawValue }
        switches += 1
    }
}

/// Takes the place of the composer while a voice note records: cancel, a live waveform, the elapsed time and stop.
struct VoiceRecordingBar: View {
    let voice: VoiceModel

    var body: some View {
        HStack(spacing: 10) {
            Button { Task { await voice.cancelRecording() } } label: {
                Image(systemName: SharedSymbols.deny).glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel recording").accessibilityIdentifier("voice-cancel")
            VoiceWaveform(levels: voice.levels)
                .frame(height: 34).frame(maxWidth: .infinity)
                .accessibilityIdentifier("voice-waveform")
            if voice.voiceModeOn {
                Text("Listening").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("voice-listening")
                VoiceModeButton(voice: voice)
            } else {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let seconds = Int(max(0, context.date.timeIntervalSince(voice.startedAt ?? context.date)))
                    Text(VoiceClock.format(seconds)).font(.system(size: 15, design: .monospaced)).monospacedDigit()
                        .accessibilityLabel("Recording time").accessibilityValue(VoiceClock.format(seconds))
                }
                .accessibilityIdentifier("voice-timer")
                MicButton(voice: voice)
            }
        }
        .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-recording-bar")
    }
}

/// The two voice switches of this iPhone. They are stored on the phone: the Mac setting "Read replies aloud" is about the Mac's speaker.
struct VoiceSettingsSection: View {
    @Bindable var voice: VoiceModel

    var body: some View {
        Section {
            Toggle("Spoken replies", isOn: $voice.spokenReplies).accessibilityIdentifier("spoken-replies")
            Toggle("Send dictation at once", isOn: $voice.sendAtOnce).accessibilityIdentifier("send-dictation")
        } header: {
            Text("Voice on this iPhone")
        } footer: {
            Text("With spoken replies on, the Mac sends the audio of each reply to a message you sent from this iPhone, and the iPhone plays it. A tap on the microphone or typing stops it.")
        }
    }
}

/// Why the last recording failed or ended, above the composer. Without it a failed recording looks like a button that flips back.
struct VoiceNotice: View {
    let voice: VoiceModel

    var body: some View {
        if let message = voice.errorMessage {
            HStack(alignment: .top, spacing: 8) {
                Label(message, systemImage: "mic.slash").font(.footnote).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if voice.needsSettings {
                    Button("Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .font(.footnote.weight(.semibold)).accessibilityIdentifier("voice-settings")
                }
                Button { voice.errorMessage = nil } label: { Image(systemName: "xmark").font(.footnote) }
                    .accessibilityLabel("Dismiss").accessibilityIdentifier("voice-error-dismiss")
            }
            .padding(.horizontal).padding(.vertical, 6)
            .background(.thinMaterial).accessibilityIdentifier("voice-error")
        }
    }
}
