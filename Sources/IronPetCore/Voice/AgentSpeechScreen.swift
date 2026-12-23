import Foundation
import IronPetKit

/// The one screen spoken text passes before it reaches an agent, in voice mode and in the desktop helper. After the layer every
/// transcription path shares (`SpeechCleanup`), it drops the app's own voice, a phantom line and a sentence with no word. Meetings and
/// dictation never call it, so "Okay" and "yeah" stay in their notes.
@MainActor
package struct AgentSpeechScreen {
    package enum Outcome: Equatable {
        case keep
        case drop(Reason)
    }

    package enum Reason: String, Equatable {
        case echo = "own voice"
        case phantom = "phantom transcript"
        case noWords = "no words"
    }

    /// Whisper writes these for silence and noise. They are never requests.
    nonisolated package static let phantoms: Set<String> = ["", "thank you", "thanks for watching", "thank you for watching", "you", "bye", "okay"]

    package let echo: DesktopEchoGuard

    package init(echo: DesktopEchoGuard) { self.echo = echo }

    /// Whether `text` is one of the lines a speech model writes for silence.
    nonisolated package static func isPhantom(_ text: String) -> Bool { phantoms.contains(DesktopFastPath.normalize(text)) }

    /// Whether the words heard between `from` and `to` are the app's own voice. A drop writes one log line, never the words.
    package func isOwnVoice(_ text: String, from: Date, to: Date, path: String) -> Bool {
        echo.isEcho(text, from: from, to: to, path: path)
    }

    /// The checks in order: own voice, phantom, no words. `answersQuestion` is true when an open question exists and "okay" may answer it.
    package func screen(_ text: String, from: Date, to: Date, path: String, answersQuestion: Bool = false) -> Outcome {
        if isOwnVoice(text, from: from, to: to, path: path) { return .drop(.echo) }
        if Self.isPhantom(text), !answersQuestion { return .drop(.phantom) }
        if !TranscriptCleanup.hasWords(text) { return .drop(.noWords) }
        return .keep
    }

    /// The voice gate's verdict. Both paths ask it here, so there is one call site.
    nonisolated package static func verdict(of gate: VoiceGate, _ text: String) async -> VoiceGateVerdict {
        await gate.verdict(text)
    }
}
