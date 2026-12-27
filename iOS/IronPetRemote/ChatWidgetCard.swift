import IronPetKit
import SwiftUI

/// Which messages of the transcript draw as a widget card, and which tool steps the transcript leaves out.
enum ChatWidgetRows {
    /// The two tools whose steps say nothing a reader needs: the card on the message is the result.
    static let hiddenTools: Set<String> = ["chat_widget_show", "chat_widget_guide"]

    /// The widget a reply draws as a card. Nil for every other message, and for a reply whose widget this app could not decode, which
    /// keeps its text.
    static func widget(of item: RemoteChatItem) -> RemoteChatWidget? {
        item.kind == "assistant" ? item.widget : nil
    }

    /// True for the step of a widget tool that did not fail. The agent may name it with or without the `mcp__<server>__` prefix. A
    /// failed step stays, because no card follows it.
    static func hides(_ item: RemoteChatItem) -> Bool {
        guard item.kind == "tool", item.ok != false, let name = item.run?.name else { return false }
        let bare = name.components(separatedBy: "__").last ?? name
        return hiddenTools.contains(bare)
    }
}

/// A reply's widget as a card: its title, then the tree the Mac built, drawn by the same view as a dashboard. Tabs and More switch on
/// the phone. A button, toggle, picker or field sends the click to the Mac, which runs the widget's script and answers with the widget.
struct ChatWidgetCard: View, Equatable {
    let itemID: String
    let widget: RemoteChatWidget
    var notice: String?
    var onAction: (String) -> Void = { _ in }
    var onValue: (DashboardValueEvent) -> Void = { _ in }
    @ChatScale(.body) private var scale

    /// Two cards are equal when they draw the same widget revision and notice. The closures only forward to the model.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.itemID == rhs.itemID && lhs.widget == rhs.widget && lhs.notice == rhs.notice
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = widget.title, !title.isEmpty {
                Text(title).font(.system(size: 15 * scale / ChatMetrics.scale, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("widget-title-\(itemID)")
            }
            DashboardNodeView(node: widget.tree, scale: scale / ChatMetrics.scale, onAction: onAction)
                .onDashboardValue(onValue)
                .environment(\.dashboardMarkdown) { AnyView(MarkdownBody(text: $0)) }
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("widget-notice-\(itemID)")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.secondary.opacity(0.2)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("widget-\(itemID)")
    }
}
