import IronPetKit
import SwiftUI

/// The dictation microphone of the chat input: it records a voice note. Voice mode shows the same recording bar as a voice note, and
/// the microphone is off while it runs, because both need the microphone.
struct VoiceButton: View {
    @ObservedObject var session: ChatViewModel

    var body: some View {
        Button { session.voice.start() } label: { Image(systemName: "mic.fill") }
            .buttonStyle(GlassCircleButtonStyle())
            .clipShape(Circle())
            .disabled(session.dictationDisabled)
            .opacity(session.dictationDisabled ? 0.4 : 1)
            .help(session.dictationDisabled ? "Dictation is off while voice mode runs" : "Record a voice note")
            .accessibilityLabel("Dictate")
            .accessibilityIdentifier("voice-button")
    }
}
