import Foundation
import IronPetKit

/// What a client that draws widgets decides from a chat item: how its row looks, which tool steps stay hidden, what VoiceOver says and
/// what copy and Read aloud use. It holds no UI, so each decision has a unit test.
package enum ChatWidgetPresentation {
    /// How the transcript draws an assistant message.
    package enum RowKind: Equatable {
        /// The text bubble. Also the answer for a message whose widget this build could not read.
        case text
        /// A card with the widget's saved view.
        case widget
    }

    package static func kind(for item: ChatItem) -> RowKind {
        guard case .assistant = item.kind, item.widget != nil else { return .text }
        return .widget
    }

    /// The tools that show a widget or teach how to write one. The Mac chat draws no step for them: the widget is the result.
    package static let hiddenTools: Set<String> = [ChatMCP.widgetShowName, "chat_widget_guide"]

    /// Whether a tool step stays out of the transcript. Agents name an MCP tool `mcp__ironpet__<tool>` or send the bare name.
    package static func hidesTool(_ item: ChatItem) -> Bool {
        guard case .tool = item.kind, let name = item.run?.name else { return false }
        return hiddenTools.contains(name) || hiddenTools.contains { name == "mcp__ironpet__" + $0 }
    }

    /// The label of the card for VoiceOver: the widget's title, or "Widget" without one.
    package static func accessibilityLabel(_ widget: ChatWidget) -> String {
        let title = widget.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Widget" : title
    }

    /// What Copy and Read aloud take: the text version of the message, never the view.
    package static func spokenText(_ item: ChatItem) -> String? {
        if case .assistant(let text) = item.kind { return text }
        return nil
    }

    /// How many points tall the card is, before it is drawn. The transcript uses it for the rows it has not laid out. `scale` is the
    /// chat text size. It errs a little tall, so the list moves less when the real height arrives.
    package static func estimatedHeight(_ widget: ChatWidget, scale: CGFloat) -> CGFloat {
        let title: CGFloat = (widget.title ?? "").isEmpty ? 0 : 24 * scale
        return 24 + title + height(widget.tree, scale: scale)
    }

    static let gap: CGFloat = 8

    static func height(_ node: DashboardNode, scale: CGFloat) -> CGFloat {
        let kids = node.children ?? []
        switch node.type {
        case "column", "card":
            guard !kids.isEmpty else { return node.type == "card" ? 40 * scale : 0 }
            let inner = kids.map { height($0, scale: scale) }.reduce(0, +) + gap * CGFloat(kids.count - 1)
            return node.type == "card" ? inner + 24 : inner
        case "row": return kids.map { height($0, scale: scale) }.max() ?? 0
        case "tabs": return 36 * scale + (kids.map { height($0, scale: scale) }.max() ?? 0)
        case "more": return 30 * scale
        case "text":
            let size: CGFloat = node.style == "title" ? 26 : 17
            let lines = max(1, Int((Double(node.text?.count ?? 0) / 70).rounded(.up)))
            return size * scale * CGFloat(lines)
        case "markdown":
            let lines = max(1, Int((Double(node.text?.count ?? 0) / 70).rounded(.up)))
            return 18 * scale * CGFloat(lines)
        case "stat": return 56 * scale
        case "list": return 36 * scale * CGFloat(max(kids.count, 1))
        case "table": return 28 * scale * CGFloat((node.rows?.count ?? 0) + 1) + 8
        case "chart": return 190 * scale
        case "range", "progress", "toggle", "stepper", "slider", "picker", "datepicker", "button", "textfield", "search", "securefield":
            return 30 * scale
        case "image", "web", "terminal": return CGFloat(node.height ?? 160)
        case "divider": return 9
        default: return 24 * scale
        }
    }
}
