import Foundation

extension ServiceDesktopScreen {
    private static let controlRoles: Set<String> = ["Button", "MenuItem", "Link", "CheckBox"]

    /// The control of the latest read whose name is `named` (whole name, any case): a button, menu item, link or checkbox, or anything
    /// that could be a send control. A rule presses only when this finds exactly one.
    package func findControl(named: String) async -> DesktopFoundControl {
        let wanted = named.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return .none }
        let hits = lastRead.compactMap { items[$0] }.filter { item in
            item.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted
                && (Self.controlRoles.contains(item.role) || DesktopSendGuard.mayBeControl(role: item.role, name: item.label))
        }.sorted { $0.id < $1.id }
        guard let first = hits.first else { return .none }
        return hits.count == 1 ? .one(id: first.id, label: first.label, role: first.role, secure: first.secure) : .several(hits.count)
    }

    /// Runs the call of a rule. The rule's consent answers the approvals the service raises, in place of the pill: a message to a person
    /// is answered only by a rule that sends, and a payment never.
    package func performForRule(_ call: DesktopToolCall, consent: @escaping @Sendable (DesktopApproval) -> Bool) async -> DesktopToolResult {
        let refused = Refused()
        let approver: @Sendable (DesktopApproval) async -> Bool = { approval in
            let yes = consent(approval)
            if !yes { refused.set() }
            return yes
        }
        var result = await DesktopService.$approver.withValue(approver) { await self.run(call) }
        if refused.value, result.isError { result.declined = true }
        return result
    }

    private final class Refused: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        func set() { lock.lock(); stored = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return stored }
    }
}
