import Foundation
import IronPetCore
import IronPetKit

/// Sends a voice note's transcript, or a spoken message, to the chat of the active agent, the pet the user selected last. The hotkey records once, on one
/// recorder, so this decides where the text goes. An agent with no chat on screen falls back to agent 1's.
@MainActor
struct VoiceTranscriptRouter {
    /// The agent the transcript goes to.
    let activeAgent: () -> String
    /// The chat view model of an agent, nil when that agent has no chat on screen.
    let model: (String) -> ChatViewModel?

    /// Whether fillers come out of a spoken message. `voice.removeFillerWords` in the app.
    var removesFillers: () -> Bool = { ConfigStore.shared.config.voice.removeFillerWords }

    /// The words without fillers when the setting is on, trimmed.
    func cleaned(_ text: String) -> String {
        // A short "um" survives the cleanup when its language is unknown, so a message with no real word is empty here.
        let enabled = removesFillers()
        if enabled, !TranscriptCleanup.hasWords(text) { return "" }
        return SpeechCleanup.clean(text: text, samples: [], removeFillers: enabled).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The agent whose chat receives the next transcript.
    var target: String {
        let id = activeAgent()
        return model(id) == nil ? AgentOwner.defaultID : id
    }

    func route(_ text: String) {
        model(target)?.receiveTranscript(text)
    }

    /// Sends a message the user said aloud to that chat as its own message.
    func routeSpoken(_ text: String) {
        let words = cleaned(text)
        guard !words.isEmpty else { return }
        model(target)?.sendSpoken(words)
    }

    /// The name of the agent whose chat takes a handed-over request, for "Passed to <name>".
    var targetName: String {
        model(target)?.agentName ?? ConfigStore.shared.config.pet.name
    }

    /// Passes a request the desktop agent handed over to that chat. A chat that is not on screen cannot take it.
    func handOver(_ request: DesktopHandoverRequest) async -> DesktopHandoverResult {
        let name = targetName
        let words = cleaned(request.words)
        guard !words.isEmpty else { return .failed("The request had no words.") }
        guard let chat = model(target) else { return .failed("\(name) has no chat open.") }
        let upload = request.context?.picture.map { ChatUpload(fileName: "window-\(Int(Date().timeIntervalSince1970)).png", data: $0) }
        // The note and the reason travel in the handover, so the selection carries only the window and the selected text.
        let outcome = await chat.sendHandoverNow(words, selection: request.context?.selection(note: nil), upload: upload,
                                                 handover: ChatHandover(reason: request.reason, note: request.note))
        return DesktopHandoverResult(outcome, name: name)
    }
}
