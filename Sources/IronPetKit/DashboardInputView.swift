#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI

private struct DashboardValueHandlerKey: EnvironmentKey {
    static let defaultValue: (DashboardValueEvent) -> Void = { _ in }
}

extension EnvironmentValues {
    var dashboardValueHandler: (DashboardValueEvent) -> Void {
        get { self[DashboardValueHandlerKey.self] }
        set { self[DashboardValueHandlerKey.self] = newValue }
    }
}

public extension View {
    /// Receives what a `textfield` or `search` in the dashboard below this view sends: the handler id and the current text.
    func onDashboardValue(_ handler: @escaping (DashboardValueEvent) -> Void) -> some View {
        environment(\.dashboardValueHandler, handler)
    }
}

/// A `textfield` or `search` node. The text is view state of this view, so a redraw of the dashboard keeps the text, the cursor and
/// the focus as long as the node stays at the same place in the tree. The script sees the text through its change and submit
/// handlers, and sets it by sending a different `value`.
struct DashboardInputField: View {
    let node: DashboardNode
    let scale: CGFloat

    @Environment(\.dashboardValueHandler) private var send
    @State private var text: String
    @State private var echo = DashboardInputEcho()
    @FocusState private var focused: Bool

    init(node: DashboardNode, scale: CGFloat) {
        self.node = node
        self.scale = scale
        _text = State(initialValue: node.value ?? "")
    }

    private var isSearch: Bool { node.type == "search" }

    /// A one-line field, or with `lines` a vertical one that is at least that many lines tall. Return still submits on the Mac.
    @ViewBuilder private var field: some View {
        if !isSearch, let lines = node.lines {
            TextField(node.placeholder ?? "", text: $text, axis: .vertical).lineLimit(lines...)
        } else {
            TextField(node.placeholder ?? "", text: $text)
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            if isSearch { Image(systemName: "magnifyingglass").foregroundStyle(.secondary) }
            field
                .textFieldStyle(.plain)
                .focused($focused)
                .submitLabel(isSearch ? .search : .done)
                .onSubmit { submit() }
                .accessibilityIdentifier(isSearch ? "dashboard-search" : "dashboard-textfield")
            if isSearch, !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
            }
        }
        .font(.system(size: 13 * scale))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(SharedTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(focused ? 0.3 : 0.08)))
        .onChange(of: text) { _, new in changed(to: new) }
        .onChange(of: node.value) { _, new in scriptSet(new ?? "") }
    }

    private func changed(to new: String) {
        guard echo.typed(new), let action = node.action else { return }
        send(DashboardValueEvent(action: action, value: new))
    }

    private func submit() {
        guard let action = node.submit else { return }
        send(DashboardValueEvent(action: action, value: text, isSubmit: true))
    }

    private func scriptSet(_ value: String) {
        if let adopted = echo.shown(value, current: text) { text = adopted }
    }
}
#endif
