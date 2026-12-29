import Foundation
import IronPetCore
import IronPetKit

/// The bubbles the Swift app raises through `Announcer` and the host raises here: chat tool approvals, a question or a finished turn,
/// desktop-control and tool approvals, automation notices, a background job's permission request, alerts, a coding agent's session
/// and the refused-requests notice. The desktop app on this computer lists their buttons (`GET /v1/bubbles`) and presses them, and
/// another client reads the same bubbles without buttons. Both apps build them in `BubbleBuilders`.
extension HostApp {
    /// How long a desktop-control or tool approval waits for Allow or Deny before it declines.
    nonisolated static let approvalTimeout: TimeInterval = 120

    /// The approvals of desktop control, settings changes and device tools. An approval shows as a bubble and waits for the answer.
    static func makeDesktopApprovals(on store: BubbleStore, timeout: TimeInterval = HostApp.approvalTimeout) -> DesktopApprovals {
        DesktopApprovals(timeout: timeout, present: { request, decide in
            let id = BubbleBuilders.desktopApprovalID(request)
            Task { @MainActor in
                store.show(BubbleBuilders.automationBubble(BubbleBuilders.desktopApprovalNotice(request, decide: decide), dismiss: { store.dismiss(id) }, open: nil))
            }
        }, dismiss: { request in
            Task { @MainActor in store.dismiss(BubbleBuilders.desktopApprovalID(request)) }
        })
    }

    /// Wires every source of bubbles to `store`. Called once from `init`, after the chats, jobs and stores exist.
    func raiseBubbles(on store: BubbleStore, signals: SignalStore, sessions: SessionStore, permissions: BackgroundPermissions) {
        // Chat tool approvals, questions and finished turns: agent 1's chat and the chat of each other agent when it starts.
        if let chat = api.chats.session(for: nil) { wireChat(chat, agent: nil, on: store) }
        let make = api.chats.makeSession
        api.chats.makeSession = { [weak self, weak store] id in
            let session = make(id)
            if let self, let store { self.wireChat(session, agent: id, on: store) }
            return session
        }
        // Automation notices.
        automationService.notice = { notice in
            store.show(BubbleBuilders.automationBubble(notice, dismiss: { store.dismiss(notice.id) }, open: nil))
        }
        automationService.dismissNotice = { id in store.dismiss(id) }
        // A background job or automation session asks for permission, with the agent's own options.
        _ = permissions.observe(raised: { request in
            store.show(BubbleBuilders.backgroundPermissionBubble(request, answer: { option in permissions.answer(request.id, optionID: option) }, openChat: {}))
        }, resolved: { id, _ in store.dismiss(BubbleBuilders.approvalID(id)) })
        // Alerts.
        signals.onNew = { signal in store.show(BubbleBuilders.signalBubble(signal)) }
        // A coding agent's session that needs the person, failed or finished.
        sessions.onAttention = { session in
            // A job waits for input only on an approval, which has its own bubble.
            guard session.source != .job || session.status != .needsInput else { return }
            store.show(BubbleBuilders.sessionBubble(session))
        }
        // Too many requests without a valid token.
        service.onAuthBurst = { Task { @MainActor in store.show(BubbleBuilders.remoteBlockedBubble()) } }
    }

    /// The callbacks agent 1's chat has in the Swift app, for one chat. A bubble names the pet that asks when it is not agent 1.
    func wireChat(_ session: ChatSession, agent: String?, on store: BubbleStore) {
        let owner = BubbleBuilders.bubbleAgent(agent)
        let petName: () -> String = { [weak session] in
            agent == nil ? ConfigStore.shared.config.pet.name : (session?.agentDisplayName ?? ConfigStore.shared.config.pet.name)
        }
        session.onApprovalNeeded = { [weak self, petName] approval in
            let heading = "\(petName()) wants to: \(approval.title)"
            store.show(BubbleBuilders.approvalBubble(id: approval.id, heading: heading, detail: approval.detail,
                                                     decide: { allow in self?.decideChatApproval(approval.id, allow: allow) }, openChat: {},
                                                     open: nil, agentID: owner, offersChat: false))
        }
        session.onApprovalResolved = { id in store.dismiss(BubbleBuilders.approvalID(id)) }
        session.onFormNeeded = { title, detail in store.show(BubbleBuilders.chatBubble(title, detail: detail, agentID: owner)) }
        session.onAttention = { [petName] title in
            store.show(BubbleBuilders.chatBubble(agent == nil ? title : "\(petName()): \(title)", agentID: owner))
        }
    }

    /// Answers a chat tool approval, whichever chat holds it.
    func decideChatApproval(_ id: UUID, allow: Bool) {
        if !api.chats.decide(id: id, allow: allow) { api.chats.session(for: nil)?.decide(id: id, allow: allow) }
    }
}
