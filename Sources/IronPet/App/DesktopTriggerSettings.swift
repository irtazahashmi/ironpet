import IronPetCore
import SwiftUI

/// Settings → Desktop agent → Triggers: the rules the user made by voice, each with a switch and Remove. It calls only `DesktopAPI`.
struct DesktopTriggerSettings: View {
    let desktop: DesktopAPI?
    @State private var rows: [DesktopAPI.TriggerRow]

    init(desktop: DesktopAPI?) {
        self.desktop = desktop
        _rows = State(initialValue: desktop?.triggerRows ?? [])
    }

    var body: some View {
        Section {
            if rows.isEmpty {
                Text("No triggers yet.").foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                HStack(spacing: 10) {
                    Text(row.line).frame(maxWidth: .infinity, alignment: .leading)
                    Toggle("Use this trigger", isOn: Binding(get: { row.rule.enabled }, set: { desktop?.setTriggerEnabled(id: row.id, $0) }))
                        .labelsHidden()
                    Button("Remove", role: .destructive) { desktop?.removeTrigger(id: row.id) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(row.line)
            }
        } header: {
            Text("Triggers")
        } footer: {
            Text("In desktop mode, say \"from now on, when I say ship it, press Send\" to make one, and \"forget ship it\" to remove it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            rows = desktop?.triggerRows ?? []
            desktop?.observeTriggers { rows = desktop?.triggerRows ?? [] }
        }
        .onDisappear { desktop?.observeTriggers(nil) }
    }
}
