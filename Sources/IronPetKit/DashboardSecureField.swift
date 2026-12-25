import Foundation

/// The text of a `securefield` and the rule for sending it: nothing for an empty field, and an empty field after a send.
public struct DashboardSecureEntry: Equatable, Sendable {
    public var text = ""

    public init(text: String = "") {
        self.text = text
    }

    /// Returns the text and clears it. Nil when the field is empty, so an empty field never submits.
    public mutating func submit() -> String? {
        guard !text.isEmpty else { return nil }
        defer { text = "" }
        return text
    }

    public var canSubmit: Bool { !text.isEmpty }
}

#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI

/// A `securefield` node. The text is view state only. It goes to the script's handler as a handle: the Mac keeps the text for one command.
struct DashboardSecureField: View {
    let node: DashboardNode
    let scale: CGFloat

    @Environment(\.dashboardValueHandler) private var send
    @State private var entry = DashboardSecureEntry()
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField(node.placeholder ?? "", text: $entry.text)
                .textFieldStyle(.plain)
                .focused($focused)
                .submitLabel(.go)
                .privacySensitive()
                .onSubmit { submit() }
                .accessibilityIdentifier("dashboard-securefield")
                .font(.system(size: 13 * scale))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 8).fill(SharedTheme.card))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(focused ? 0.3 : 0.08)))
            if let label = node.label, !label.isEmpty {
                Button { submit() } label: { Text(label).font(.system(size: 12 * scale)).lineLimit(1) }
                    .buttonStyle(DashboardToneButtonStyle(color: DashboardColors.tone("good")))
                    .disabled(!entry.canSubmit)
                    .accessibilityIdentifier("dashboard-securefield-submit")
            }
        }
    }

    private func submit() {
        guard let action = node.submit, let text = entry.submit() else { return }
        send(DashboardValueEvent(action: action, value: text, isSubmit: true, isSecret: true))
    }
}
#endif
