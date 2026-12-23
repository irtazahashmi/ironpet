import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// One line under a setting that needs a permission: "Microphone: not allowed" and a link to its row on the Permissions page.
struct PermissionStatusLine: View {
    let row: PermissionRow
    let open: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Label(row.lineText, systemImage: SharedSymbols.warning)
            Spacer(minLength: 8)
            Button("Open in Permissions", action: open).buttonStyle(.borderless)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("permissionLine.\(row.permission.rawValue)")
    }
}

/// The status lines of one Settings page, for the permissions it lists that are not granted. Shows nothing when all are granted.
struct PermissionStatusLines: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    let page: PermissionPage
    var alsoShow: Set<SystemPermission> = []
    /// Limits the lines to these permissions, for a page that puts different lines under different switches.
    var only: Set<SystemPermission>?

    var body: some View {
        let lines = PermissionsAPI.lines(for: page, config: store.config, rows: model.permissionRows,
                                         systemNotifications: model.alsoSystemNotifications, alsoShow: alsoShow)
        ForEach(lines.filter { only?.contains($0.permission) ?? true }) { row in
            PermissionStatusLine(row: row) { model.showPermission(row.permission) }
        }
    }
}

extension View {
    /// Reads the statuses of the permissions this page lists when it appears, when the list changes and when the app becomes
    /// active again. Reads only those, so a page never asks about Automation.
    func permissionStatusRefresh(_ model: SettingsModel, page: PermissionPage, alsoShow: Set<SystemPermission> = []) -> some View {
        modifier(PermissionStatusRefresh(model: model, page: page, alsoShow: alsoShow))
    }
}

private struct PermissionStatusRefresh: ViewModifier {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    let page: PermissionPage
    let alsoShow: Set<SystemPermission>
    @State private var activations = 0

    private struct Key: Equatable {
        var wanted: [SystemPermission]
        var activations: Int
    }

    func body(content: Content) -> some View {
        let key = Key(wanted: PermissionsAPI.permissions(for: page, config: store.config, systemNotifications: model.alsoSystemNotifications,
                                                         alsoShow: alsoShow), activations: activations)
        content
            .task(id: key) { await model.refreshPermissionLines(key.wanted) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in activations += 1 }
    }
}
