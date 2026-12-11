#if canImport(SwiftUI) && os(iOS)
import SwiftUI

/// A list item that a left swipe opens to show its actions as buttons, like `swipeActions` in a `List`. The dashboard list is a
/// stack, not a `List`, so the row does the swipe itself. A `bad` action is red and the others take their tone colour, or blue.
struct DashboardSwipeRow<Content: View>: View {
    let actions: [DashboardItemAction]
    let scale: CGFloat
    let onAction: (String) -> Void
    @ViewBuilder let content: () -> Content

    @State private var open = false
    @GestureState private var drag: CGFloat = 0

    private var buttonWidth: CGFloat { 76 * scale }
    private var revealed: CGFloat { buttonWidth * CGFloat(actions.count) }
    private var offset: CGFloat { min(0, max(-revealed, (open ? -revealed : 0) + drag)) }

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 0) {
                ForEach(Array(actions.enumerated()), id: \.offset) { _, action in button(action) }
            }
            .frame(width: revealed)
            content()
                .background(SharedTheme.card)
                .allowsHitTesting(!open)
                .overlay { if open { Color.clear.contentShape(Rectangle()).onTapGesture { withAnimation { open = false } } } }
                .offset(x: offset)
        }
        .clipped()
        .simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .updating($drag) { value, state, _ in
                    if abs(value.translation.width) > abs(value.translation.height) { state = value.translation.width }
                }
                .onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    withAnimation(.easeOut(duration: 0.15)) { open = (open ? -revealed : 0) + value.translation.width < -revealed / 2 }
                }
        )
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                Button(action.label) { run(action) }
            }
        }
    }

    private func button(_ action: DashboardItemAction) -> some View {
        Button { run(action) } label: {
            VStack(spacing: 3) {
                if let symbol = action.symbol { Image(systemName: symbol).font(.system(size: 15 * scale)) }
                Text(action.label).font(.system(size: 11 * scale, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(width: buttonWidth)
            .frame(maxHeight: .infinity)
            .background(background(action.tone))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("dashboard-item-action-\(action.label)")
    }

    private func background(_ tone: String?) -> Color {
        tone == nil ? .blue : DashboardColors.tone(tone)
    }

    private func run(_ action: DashboardItemAction) {
        withAnimation { open = false }
        if let id = action.action { onAction(id) }
    }
}
#endif
