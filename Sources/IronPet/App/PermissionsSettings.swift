import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// Settings → Permissions: every macOS permission ironpet uses, what it is for, and whether it is allowed.
struct PermissionsSettings: View {
    @ObservedObject var model: SettingsModel
    @State private var rows: [PermissionRow] = []

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    ForEach(rows) { row in
                        PermissionRowView(row: row) { allow(row.permission) }
                            .id(row.permission)
                    }
                } footer: {
                    Text("ironpet asks macOS only when you press Allow or turn on a feature that needs the permission. Changes you make in System Settings show here when you come back.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .onChange(of: rows) { _, _ in scrollToFocus(proxy) }
            .onChange(of: model.permissionFocus) { _, _ in scrollToFocus(proxy) }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        guard let api = model.permissions else { return }
        rows = await api.refresh()
    }

    private func allow(_ permission: SystemPermission) {
        guard let api = model.permissions else { return }
        Task { rows = await api.allow(permission) }
    }

    private func scrollToFocus(_ proxy: ScrollViewProxy) {
        guard let focus = model.permissionFocus, !rows.isEmpty else { return }
        // A permission with no row here (iTerm2 not installed) has nothing to scroll to; drop the focus.
        guard rows.contains(where: { $0.permission == focus }) else { model.permissionFocus = nil; return }
        withAnimation { proxy.scrollTo(focus, anchor: .top) }
        model.permissionFocus = nil
    }
}

private struct PermissionRowView: View {
    let row: PermissionRow
    let allow: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                Text(row.purpose).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            statusLabel
            if row.showsAllow {
                Button("Allow", action: allow)
                    .accessibilityLabel("Allow \(row.title)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("permissions.row.\(row.permission.rawValue)")
    }

    @ViewBuilder private var statusLabel: some View {
        switch row.status {
        case .granted:
            Label(row.statusText, systemImage: SharedSymbols.done).foregroundStyle(.green)
        case .denied, .restricted:
            Label(row.statusText, systemImage: SharedSymbols.warning).foregroundStyle(.orange)
        case .notDetermined, .unavailable:
            Text(row.statusText).foregroundStyle(.secondary)
        }
    }
}
