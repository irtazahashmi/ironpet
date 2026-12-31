import Foundation
import IronPetCore

extension HostApp {
    /// What an automation does with its result on the server, as the Mac app's `AppDelegate` wires it: a notice in the main chat
    /// (`postNotice`, per agent in `agentChats`) and the runs that get an agent session of their own (`runSession`, for `session: new`
    /// and `own`). Without `postNotice` a shell automation always raised a "Waiting for you" bubble and ignored `quiet`, and without
    /// `runSession` every `session: new` prompt failed with "no agent". Called once from `init`, after the chats and the memory job exist.
    ///
    /// The Mac does three more things after a run. The host does the history refresh and the memory note. It has no log window, so
    /// nothing opens one.
    func wireAutomationReports(permissions: BackgroundPermissions) {
        let service = automationService
        let chat = api.chats.session(for: nil)
        service.postNotice = { [weak chat] kind, title, text, triggers in
            chat?.postSystemNotice(kind: kind, text: text, title: title, triggersTurn: triggers)
        }
        service.forkSource = { [weak chat] automation in
            guard let chat, chat.agent.id == AutomationPrompt.agentID(automation) else { return nil }
            return chat.sessionID
        }
        // The chat of every other agent, as it starts.
        let make = api.chats.makeSession
        api.chats.makeSession = { [weak service] id in
            let session = make(id)
            service?.agentChats[id] = .init(
                postNotice: { [weak session] kind, title, text, triggers in session?.postSystemNotice(kind: kind, text: text, title: title, triggersTurn: triggers) },
                forkSource: { [weak session] automation in
                    guard let session, session.agent.id == AutomationPrompt.agentID(automation) else { return nil }
                    return session.sessionID
                })
            return session
        }
        let workspace = service.store.paths.workspace
        let spawner = spawner
        let reflector = hostJobs.reflector
        service.runSession = { [weak service, weak chat, weak reflector] automation, prompt, fork in
            let agent = AutomationPrompt.agentID(automation)
            let result = await AutomationSession.run(automation, prompt: prompt, workspace: workspace, spawner: spawner, fork: fork,
                                                     onNote: { service?.record(automation.id, "warning", $0) },
                                                     permissions: permissions)
            chat?.refreshHistory()
            if case .success(let answer) = result {
                reflector?.automationFinished(id: automation.id, name: automation.name, answer: answer, agent: agent, quiet: automation.action.quietReplies)
            }
            return result
        }
    }
}
