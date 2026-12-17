import Foundation
import IronPetCore

/// Sends a voice note's transcript, or a spoken message, to the chat of the active agent, the pet the user selected last. The hotkey records once, on one
/// recorder, so this decides where the text goes. An agent with no chat on screen falls back to agent 1's.
@MainActor
struct VoiceTranscriptRouter {
    /// The agent the transcript goes to.
    let activeAgent: () -> String
    /// The chat view model of an agent, nil when that agent has no chat on screen.
    let model: (String) -> ChatViewModel?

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
        model(target)?.sendSpoken(text)
    }

    /// The name of the agent whose chat takes a handed-over request, for "Passed to <name>".
    var targetName: String {
        model(target)?.agentName ?? ConfigStore.shared.config.pet.name
    }

    /// Passes a request the desktop agent handed over to that chat. A chat that is not on screen cannot take it.
    func handOver(_ request: DesktopHandoverRequest) async -> DesktopHandoverResult {
        let name = targetName
        guard let chat = model(target) else { return .failed("\(name) has no chat open.") }
        let upload = request.context?.picture.map { ChatUpload(fileName: "window-\(Int(Date().timeIntervalSince1970)).png", data: $0) }
        let outcome = await chat.sendHandoverNow(request.words, selection: request.context?.selection(note: request.note), upload: upload)
        return DesktopHandoverResult(outcome, name: name)
    }
}
