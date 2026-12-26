import Foundation

/// The user's answer to a question from inside `apps_call`.
package struct AppsDecision: Equatable, Sendable {
    package var allow: Bool
    /// True when the user chose to stop being asked about this one tool.
    package var always: Bool
    package init(allow: Bool, always: Bool = false) { self.allow = allow; self.always = always }
}

/// Asks the user before `apps_call` runs a tool that sends, posts, deletes or pays.
@MainActor
package protocol AppsApprover: AnyObject {
    /// `caller` is the `x-ironpet-caller` of the request (`job:<id>` or `automation:<id>`), nil for a chat. `agent` is the calling agent's id.
    /// `offerAlways` is false for a tool that has no connection record to remember the choice in.
    func ask(title: String, detail: String, caller: String?, agent: String?, offerAlways: Bool) async -> AppsDecision
}

package enum AppsApprovalOptions {
    package static let allowOnce = PermissionOption(id: "allow_once", name: "Allow once", kind: "allow_once")
    package static let allowAlways = PermissionOption(id: "allow_always", name: "Always allow", kind: "allow_always")
    package static let deny = PermissionOption(id: "reject_once", name: "Deny", kind: "reject_once")

    package static func options(offerAlways: Bool) -> [PermissionOption] { offerAlways ? [allowOnce, allowAlways, deny] : [allowOnce, deny] }

    package static func decision(_ decision: ApprovalDecision) -> AppsDecision {
        AppsDecision(allow: decision.allow, always: decision.allow && decision.optionID == allowAlways.id)
    }
}

/// Shows the question on the calling agent's chat card, or, for a job, an automation or a chat that is not running, as a background
/// permission request. Both already reach the Mac, the iPhone and the desktop app.
@MainActor
package final class AppsApprovals: AppsApprover {
    private let chats: (String?) -> ChatSession?
    private let background: () -> BackgroundPermissions?

    package init(chats: @escaping (String?) -> ChatSession?, background: @escaping () -> BackgroundPermissions?) {
        self.chats = chats
        self.background = background
    }

    package func ask(title: String, detail: String, caller: String?, agent: String?, offerAlways: Bool) async -> AppsDecision {
        let options = AppsApprovalOptions.options(offerAlways: offerAlways)
        if caller == nil, let session = chats(agent) {
            return await withCheckedContinuation { continuation in
                session.askApp(title: title, detail: detail, options: options) { continuation.resume(returning: AppsApprovalOptions.decision($0)) }
            }
        }
        guard let background = background() else { return AppsDecision(allow: false) }
        let owner: String, source: String
        if let caller, caller.hasPrefix("job:") {
            owner = String(caller.dropFirst("job:".count))
            source = "A background job"
        } else if let caller, caller.hasPrefix("automation:") {
            owner = caller
            source = "An automation"
        } else {
            owner = "chat:\(agent ?? AgentOwner.defaultID)"
            source = "The chat"
        }
        var call = ACPToolCall(id: UUID().uuidString, title: title, kind: "other", toolName: "apps_call")
        call.permissionOptions = options
        return await withCheckedContinuation { continuation in
            background.ask(owner: owner, source: source, call: call, card: (title, detail), respond: {
                continuation.resume(returning: AppsApprovalOptions.decision($0))
            }, timedOut: { _ in })
        }
    }
}
