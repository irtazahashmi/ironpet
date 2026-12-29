import Foundation
import IronPetKit

/// The bubbles that ask the person for a decision or announce an automation: a chat tool approval, a background job's permission request,
/// an automation notice, a desktop-control approval and a device's pairing request. The Mac app's `Announcer` and the server's
/// `HostApp+Bubbles` build them here, so both raise the same ids, text and buttons.
package enum BubbleBuilders {
    // MARK: Chat tool approvals

    package static func approvalID(_ id: UUID) -> String { "approval:\(id.uuidString)" }

    /// The id a bubble carries for the pet that raised it. Agent 1 and no pet carry none.
    package nonisolated static func bubbleAgent(_ id: String?) -> String? {
        guard let id, !id.isEmpty, id != AgentOwner.defaultID else { return nil }
        return id
    }

    /// The Allow and Deny bubble of a chat tool request. Only the Mac answers it.
    package static func approvalBubble(id: UUID, heading: String, detail: String, decide: @escaping (Bool) -> Void, openChat: @escaping () -> Void,
                                       open: (() -> Void)?, agentID: String? = nil, offersChat: Bool = true) -> BubbleDraft {
        var actions: [BubbleDraft.Button] = [
            .init("allow", "Allow", style: .primary) { decide(true) },
            .init("deny", "Deny", style: .destructive) { decide(false) },
        ]
        // The server has no window to open, so it leaves the button out.
        if offersChat { actions.append(.init("open-chat", "Open chat", run: openChat)) }
        return BubbleDraft(id: approvalID(id), symbol: SharedSymbols.approval, tint: .orange, title: heading, body: String(detail.prefix(240)),
                           actions: actions, onTap: open, macOnly: true, agentID: agentID)
    }

    // MARK: Meeting summary

    package static let meetingSummaryID = "meeting-summary"

    /// A meeting summary was written. The button and a tap on the bubble open it.
    package static func meetingSummaryBubble(_ url: URL, open: @escaping () -> Void, now: Date = Date()) -> BubbleDraft {
        BubbleDraft(id: meetingSummaryID, symbol: "doc.text.fill", tint: .green, title: "Meeting summary ready",
                    body: url.deletingLastPathComponent().lastPathComponent,
                    actions: [.init("open-summary", "Open summary", style: .primary) { open() }], onTap: open,
                    expires: now.addingTimeInterval(60))
    }

    // MARK: Background permission

    package static func backgroundPermissionBubble(_ request: BackgroundPermissions.Request, answer: @escaping (String) -> Void,
                                                   openChat: @escaping () -> Void) -> BubbleDraft {
        let actions = request.options.map { option in
            BubbleDraft.Button("option:\(option.id)", option.name, style: option.allows ? .primary : option.kind.hasPrefix("reject") ? .destructive : .normal) {
                answer(option.id)
            }
        }
        return BubbleDraft(id: approvalID(request.id), symbol: SharedSymbols.approval, tint: .orange, title: request.heading,
                           body: String(request.detail.prefix(240)), actions: actions, macOnly: true)
    }

    // MARK: Automations

    package static func automationBubble(_ notice: AutomationNotice, dismiss: @escaping () -> Void, open: (() -> Void)?,
                                         opener: URLOpener = UnsupportedURLOpener()) -> BubbleDraft {
        let tint: BubbleTint
        switch notice.tint {
        case .info: tint = .cyan
        case .good: tint = .green
        case .bad: tint = .red
        case .warn: tint = .orange
        }
        let actions = notice.buttons.enumerated().map { index, button in
            BubbleDraft.Button(button.openURL == nil ? "button:\(index)" : Bubble.Action.openURLID, button.title,
                               style: button.primary ? .primary : button.destructive ? .destructive : .normal) {
                dismiss()
                if let url = button.openURL { try? opener.open(url) }
                button.run()
            }
        }
        return BubbleDraft(id: notice.id, symbol: notice.symbol, tint: tint, title: notice.title, subtitle: notice.subtitle, body: notice.body,
                      actions: actions, onTap: open, expires: notice.expires.map { Date().addingTimeInterval($0) }, macOnly: notice.macOnly,
                      notificationID: notice.notificationID)
    }

    // MARK: Desktop control

    package static func desktopApprovalID(_ request: DesktopApproval) -> String { "desktop-approval:\(request.id.uuidString)" }

    /// The approval bubble for an action an agent wants to take. An action that runs on another device says "Runs on: <device>".
    package static func desktopApprovalNotice(_ request: DesktopApproval, decide: @escaping (Bool) -> Void) -> AutomationNotice {
        AutomationNotice(
            id: desktopApprovalID(request), symbol: SharedSymbols.approval, tint: .warn, title: request.title,
            subtitle: request.runsOn.map { "Runs on: \($0)" } ?? "An agent wants to act on your Mac.", body: request.detail,
            buttons: [.init(title: "Approve", primary: true) { decide(true) }, .init(title: "Reject", destructive: true) { decide(false) }],
            systemNotification: true, macOnly: true)
    }

    // MARK: Remote devices

    package static func remotePairingID(_ id: String) -> String { "remote-pairing:\(id)" }

    /// The bubble for a phone that sent a valid pairing code. Allow gives it a token that reads and changes tasks on this Mac, so the
    /// bubble says so and expires with the code.
    package static func remotePairingBubble(_ request: RemotePairingRequest, machine: String, allow: @escaping () -> Void, deny: @escaping () -> Void) -> BubbleDraft {
        let mac = request.kind == .mac
        let lifetime = request.comparison == nil ? RemoteService.codeLifetime : RemoteService.askLifetime
        // A phone that asked from its own screen shows the same six digits. Without them matching, Allow would trust whoever asked first.
        let body: String
        if let digits = request.comparison, request.kind == .windows {
            body = "Code \(digits). Allow only if \(request.deviceName) shows the same six digits and you just asked to connect it yourself. Allow gives that computer Full control of this server."
        } else if let digits = request.comparison {
            body = "Code \(digits). Allow only if this phone shows the same six digits and you just asked to pair it yourself. Allow gives it a token that reads and changes tasks on this Mac."
        } else if mac {
            body = "This Mac asked to pair and sync with this one. It gets the same access as a paired phone. Only allow it if you just pasted the pairing link into it yourself."
        } else {
            body = "This device asked to pair with the remote API. Only allow it if you just scanned the pairing code yourself."
        }
        return BubbleDraft(id: remotePairingID(request.id), symbol: request.kind == .windows ? SharedSymbols.sourceComputer : mac ? "laptopcomputer" : SharedSymbols.sourceIPhone, tint: .blue,
               title: "Allow \(request.deviceName) to connect to \(machine)?", body: body,
               actions: [.init("allow", "Allow", style: .primary, run: allow), .init("deny", "Deny", style: .destructive, run: deny)],
               expires: request.created.addingTimeInterval(lifetime), macOnly: true)
    }

    package static func remotePairedID(_ id: String) -> String { "remote-paired:\(id)" }

    /// The notice for a phone or desktop app that paired with a valid code and was let in at once. Remove signs it out. The notice is
    /// Mac-only, so a phone sees its text without the button, and it stays for the time a pairing code lives.
    package static func remotePairedBubble(_ device: RemoteDevice, machine: String, remove: @escaping () -> Void, now: Date = Date()) -> BubbleDraft {
        let desktop = device.kind == .windows
        return BubbleDraft(id: remotePairedID(device.id), symbol: desktop ? SharedSymbols.sourceComputer : SharedSymbols.sourceIPhone, tint: .blue,
                           title: "\(device.name) paired with \(machine)",
                           body: desktop ? "It paired with a pairing code and has Full control. Remove it if you did not pair it yourself."
                                         : "It paired with a pairing code and reads and changes tasks on this Mac. Remove it if you did not pair it yourself.",
                           actions: [.init("remove", "Remove", style: .destructive, run: remove)],
                           expires: now.addingTimeInterval(RemoteService.codeLifetime), macOnly: true)
    }

    /// Too many requests without a valid token. One bubble per lockout, replaced if it comes again.
    package static func remoteBlockedBubble() -> BubbleDraft {
        BubbleDraft(id: "remote:blocked", symbol: "exclamationmark.shield", tint: .orange, title: "Remote API: blocked requests",
               body: "Several requests without a valid device token arrived. The remote API ignores unauthenticated requests for five minutes.",
               expires: Date().addingTimeInterval(60))
    }

    // MARK: Notices with no buttons (the server's; the Mac app builds its own, which also open windows)

    /// A turn finished or a question waits. Clicking it opens the chat of the pet named by `agentID`, which is the client's job.
    package static func chatBubble(_ title: String, detail: String = "Click to open the chat.", agentID: String? = nil) -> BubbleDraft {
        BubbleDraft(id: "chat", symbol: "bubble.left.fill", tint: .accent, title: title, body: detail, expires: Date().addingTimeInterval(20), agentID: agentID)
    }

    /// An alert from a watcher, a job or an agent. A done alert goes away sooner.
    package static func signalBubble(_ signal: Signal, notificationID: String? = nil) -> BubbleDraft {
        let quiet = signal.mood == .done
        return BubbleDraft(id: "signal:\(signal.id)", symbol: signal.symbol, tint: quiet ? .green : signal.mood == .failed ? .red : .orange,
                           title: signal.label, subtitle: signal.subtitle, body: signal.title,
                           expires: Date().addingTimeInterval(quiet ? 15 : 40), notificationID: notificationID)
    }

    /// A coding agent's session needs the person, failed or finished.
    package static func sessionBubble(_ session: AgentSession) -> BubbleDraft {
        let tint: BubbleTint, symbol: String
        switch session.status {
        case .needsInput: tint = .orange; symbol = SharedSymbols.approval
        case .failed: tint = .red; symbol = "xmark.octagon.fill"
        case .done: tint = .green; symbol = SharedSymbols.done
        case .running: tint = .accent; symbol = "circle.dotted"
        case .idle: tint = .secondary; symbol = "circle"
        }
        let body = session.status == .needsInput ? (session.detail ?? session.prompt) : (session.summary ?? session.prompt)
        return BubbleDraft(id: "session:\(session.id)", symbol: symbol, tint: tint, title: "\(session.workspaceName): \(session.status.label)",
                           subtitle: session.source.displayName, body: body, expires: Date().addingTimeInterval(session.status == .done ? 15 : 45))
    }
}
