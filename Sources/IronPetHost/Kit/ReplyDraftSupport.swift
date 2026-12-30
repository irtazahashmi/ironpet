import Foundation
import IronPetCore
import IronPetKit

/// The parts of a reply draft that do not read a screen, shared by the Mac server's `ReplyDraftController` and the cross-platform
/// `ReplyComposer`: what ironpet knows about the people in the conversation, and the agent that writes the draft.
package enum ReplyDraftSupport {
    /// What ironpet knows about the user and the people in the conversation: memory notes, open tasks and, when screen capture has
    /// stored any, recent screen text. Only stored data is read; nothing new is captured. `store` is nil on a host without capture.
    @MainActor
    package static func context(for conversation: String, api: IronPetAPI?, store: CaptureStore?) -> String {
        let memory = EntityMemoryStore.shared
        let config = ConfigStore.shared.config
        let names = ReplyDraft.names(in: conversation)
        let lowerNames = names.map { $0.lowercased() }
        let tasks = (api?.tasks.suggestions ?? []).filter { item in
            let text = (item.title + " " + (item.waitingOn ?? "")).lowercased()
            return lowerNames.contains { text.contains($0) }
        }.prefix(5).map(\.title)
        var screen: [String] = []
        if config.screenCapture.enabled, let store {
            for name in names { screen += store.search(name, limit: 2).map(\.snippet) }
        }
        let own = ReplyDraft.userNames(fullName: NSFullUserName(), configured: config.replyDraft.myNames, identity: api?.memory?.userIdentity() ?? UserIdentity())
        return ReplyDraft.contextBlock(me: memory.draftRecall(naming: conversation, bytes: 1_500, ownNames: own),
                                       people: memory.recall(.people, project: nil, bytes: 2_000, naming: conversation),
                                       tasks: Array(tasks), screen: Array(screen.prefix(4)))
    }

    /// The agent picked in Settings (else the active one) drafts the reply: a tool-less turn on the picked model, else its cheap model.
    @MainActor
    package static func draft(_ prompt: String, api: IronPetAPI, spawner: ProcessSpawner) async -> Result<String, ReflectionError> {
        let id = api.chats.activeAgentID
        let kind = api.agentRecords?.registry.list().first { $0.id == id }?.agentCli ?? api.chats.session(for: id)?.agent.id
        guard let kind else { return .failure(ReflectionError("no agent is set up")) }
        let reader = ConfigStore.shared.config.replyDraft.reader(chatAgent: kind)
        return await ReflectionAgent.run(prompt: prompt, reader: reader, spawner: spawner, scratch: "reply-draft", feature: .replyDraft,
                                         refusal: "\(PetName.current)'s reply draft only answers", settings: "General", timeout: 60)
    }
}
