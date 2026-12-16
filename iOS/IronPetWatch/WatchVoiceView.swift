import IronPetKit
import SwiftUI

/// Watch voice chat screen: status, scrollable reply text, Talk/Stop, Mute, End, New chat,
/// and Digital Crown volume control. No settings on watch in v1.
struct WatchVoiceView: View {
    let session: WatchVoiceSession
    let audioEngine: WatchAudioEngine

    @State private var volume: Double
    @State private var localError: String?

    init(session: WatchVoiceSession, audioEngine: WatchAudioEngine) {
        self.session = session
        self.audioEngine = audioEngine
        _volume = State(initialValue: audioEngine.volume)
    }

    var body: some View {
        VStack(spacing: 6) {
            statusHeader

            ScrollView {
                Text(displayText)
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("watch-voice-reply")
            }

            talkButton

            HStack(spacing: 6) {
                Button {
                    session.toggleMute()
                } label: {
                    Image(systemName: session.isMuted ? "mic.slash.fill" : "mic.fill")
                }
                .tint(session.isMuted ? .orange : .secondary)
                .accessibilityLabel(session.isMuted ? "Unmute" : "Mute")
                .accessibilityIdentifier("watch-voice-mute")

                Button(role: .destructive) {
                    Task {
                        audioEngine.stopRecording()
                        await session.endSession()
                    }
                } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("End")
                .accessibilityIdentifier("watch-voice-end")

                Button {
                    Task {
                        audioEngine.stopRecording()
                        await session.startNewChat()
                    }
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("New chat")
                .accessibilityIdentifier("watch-voice-new-chat")
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 6)
        .focusable(true)
        .digitalCrownRotation(
            $volume,
            from: 0.0,
            through: 1.0,
            by: 0.05,
            sensitivity: .medium,
            isContinuous: false,
            isHapticFeedbackEnabled: true
        )
        .onChange(of: volume) { _, newValue in
            audioEngine.volume = newValue
        }
        .task {
            await session.prepareSession()
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusLabel)
                .font(.caption2)
                .lineLimit(1)
                .accessibilityIdentifier("watch-voice-status")
            Spacer(minLength: 0)
            if session.isMuted {
                Text("Muted")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var talkButton: some View {
        Button {
            Task { await toggleListening() }
        } label: {
            Label(
                session.state == .listening ? "Stop" : "Talk",
                systemImage: session.state == .listening ? "stop.fill" : "waveform"
            )
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(session.state == .listening ? .red : .accentColor)
        .disabled(session.state == .thinking)
        .accessibilityIdentifier("watch-voice-talk")
    }

    private var displayText: String {
        if let localError { return localError }
        if case .error(let message) = session.state { return message }
        if !session.replyText.isEmpty { return session.replyText }
        if !session.transcriptText.isEmpty { return session.transcriptText }
        return "Tap Talk to speak."
    }

    private var statusLabel: String {
        switch session.state {
        case .idle: return "Ready"
        case .listening: return "Listening"
        case .thinking: return "Thinking…"
        case .speaking: return "Speaking"
        case .error: return "Error"
        }
    }

    private var statusColor: Color {
        switch session.state {
        case .idle: return .secondary
        case .listening: return .red
        case .thinking: return .yellow
        case .speaking: return .green
        case .error: return .orange
        }
    }

    private func toggleListening() async {
        localError = nil
        if session.state == .listening {
            audioEngine.stopRecording()
            await session.stopListening()
            return
        }

        await session.startListening()
        guard session.state == .listening else { return }

        do {
            try await audioEngine.startRecording { pcm in
                Task { @MainActor in
                    await session.sendAudioFrame(pcm)
                }
            }
        } catch {
            localError = error.localizedDescription
            await session.endSession()
        }
    }
}
