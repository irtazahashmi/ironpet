import Foundation

/// What Settings → Desktop agent → Triggers calls. The view never touches the store.
extension DesktopAPI {
    /// One row of the list: the rule, and the line that describes it.
    package struct TriggerRow: Equatable, Identifiable {
        package var rule: DesktopTriggerRule
        package var line: String
        package var id: UUID { rule.id }
    }

    /// The rules, in the order they were made.
    package var triggerRules: [DesktopTriggerRule] { triggerStore?.rules ?? [] }

    package var triggerRows: [TriggerRow] { triggerRules.map { TriggerRow(rule: $0, line: DesktopTriggerText.settingsLine($0)) } }

    package func setTriggerEnabled(id: UUID, _ on: Bool) { triggerStore?.setEnabled(id: id, on) }

    package func removeTrigger(id: UUID) { triggerStore?.remove(id: id) }

    /// Calls `handler` after any change, so the list can read again. One observer: the Settings page sets it while it shows and passes nil after.
    package func observeTriggers(_ handler: (() -> Void)?) { triggerStore?.onChange = handler ?? {} }
}
