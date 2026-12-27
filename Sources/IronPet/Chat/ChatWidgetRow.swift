import IronPetCore
import IronPetKit
import SwiftUI

/// The card of an assistant message that has a widget: the saved view, drawn with the dashboards' own components, under the widget's
/// title. It draws the tree and nothing else, so showing or scrolling to a row runs no script. A click calls `onClick` or `onValue`,
/// and the model puts the new view on the message.
struct ChatWidgetRow: View, Equatable {
    let itemID: UUID
    let widget: ChatWidget
    /// Why the last click did nothing, shown under the card for a few seconds.
    var problem: String?
    var onClick: (String) -> Void
    var onValue: (DashboardValueEvent) async -> Void
    var onReply: () -> Void = {}
    var onAsk: () -> Void = {}
    var onCopy: () -> Void = {}
    var highlighted = false
    var speech: SpeakButton.State?
    @Environment(\.textScale) private var textScale
    @State private var values = DashboardValueQueue()

    /// Two rows are the same when they draw the same view of the same message at the same size. A message's text never changes once it has a widget (streamed text opens a new message),
    /// so the closures' copy of the item stays right. The closures differ on every render.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.itemID == rhs.itemID && lhs.widget.revision == rhs.widget.revision && lhs.widget.tree == rhs.widget.tree
            && lhs.widget.title == rhs.widget.title && lhs.problem == rhs.problem && lhs.highlighted == rhs.highlighted
            && lhs.speech?.speaking == rhs.speech?.speaking
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            PetAvatar(size: 24)
            VStack(alignment: .leading, spacing: 4) {
                card
                if let problem {
                    Label(problem, systemImage: SharedSymbols.warning)
                        .scaledFont(11.5)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat-widget-problem")
                }
            }
            Spacer(minLength: 30)
        }
        .background { if highlighted { RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.18)) } }
        .contentShape(Rectangle())
        .contextMenu { RowMenu(onReply: onReply, onAsk: onAsk, onCopy: onCopy, speech: speech) }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = widget.title, !title.isEmpty {
                Text(title).scaledFont(13, weight: .semibold).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            DashboardNodeView(node: widget.tree, scale: textScale, onAction: onClick)
                .equatable()
                .onDashboardValue { event in
                    // A widget takes no passwords.
                    guard !event.isSecret else { return }
                    values.enqueue(event) { await onValue($0) }
                }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ChatWidgetPresentation.accessibilityLabel(widget))
        .accessibilityIdentifier("chat-widget")
    }
}
