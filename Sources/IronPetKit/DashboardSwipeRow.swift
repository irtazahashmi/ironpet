#if canImport(SwiftUI) && os(iOS)
import SwiftUI

/// A list item that a left swipe opens to show its actions as buttons, like `swipeActions` in a `List`. The dashboard list is a
/// stack, not a `List`, so the row does the swipe itself. The buttons take only the width the swipe has revealed, so a closed row
/// draws like a row without actions. A `bad` action is red and the others take their tone colour, or blue.
struct DashboardSwipeRow<Content: View>: View {
    let actions: [DashboardItemAction]
    let scale: CGFloat
    let onAction: (String) -> Void
    @ViewBuilder let content: () -> Content

    @State private var open = false
    /// True while a close animation runs, so the buttons stay in the tree until the content has slid back over them.
    @State private var closing = false
    @GestureState private var drag: CGFloat = 0
    /// The finger's travel from iOS 18, where a UIKit pan recogniser drives the swipe and not `drag`.
    @State private var pan: CGFloat = 0

    private var buttonWidth: CGFloat { 76 * scale }
    private var revealed: CGFloat { buttonWidth * CGFloat(actions.count) }
    private var stripShown: Bool { offset != 0 || closing }
    private var offset: CGFloat { min(0, max(-revealed, (open ? -revealed : 0) + drag + pan)) }

    var body: some View {
        ZStack(alignment: .trailing) {
            content()
                .contentShape(Rectangle())
                .allowsHitTesting(!open)
                .overlay { if open { Color.clear.contentShape(Rectangle()).onTapGesture { close() } } }
                .offset(x: offset)
        }
        // An overlay takes the row's height, so buttons taller than a short row do not stretch it.
        .overlay(alignment: .trailing) {
            if stripShown {
                HStack(spacing: 0) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { _, action in button(action) }
                }
                .frame(width: revealed)
                .frame(width: -offset, alignment: .leading)
                .clipped()
            }
        }
        .clipped()
        .modifier(SwipeGesture(
            drag: $drag,
            pan: $pan,
            onEnd: { travel in set(open: (open ? -revealed : 0) + travel < -revealed / 2, animation: .easeOut(duration: 0.15)) }
        ))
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

    private func close() { set(open: false, animation: .default) }

    private func set(open value: Bool, animation: Animation) {
        if open && !value { closing = true }
        withAnimation(animation, completionCriteria: .logicallyComplete) { open = value; pan = 0 } completion: { closing = false }
    }

    private func run(_ action: DashboardItemAction) {
        close()
        if let id = action.action { onAction(id) }
    }
}

/// The row's swipe. From iOS 18 it is a UIKit pan recogniser whose delegate fails it at once for a vertical movement, so the scroll
/// view always pans a vertical drag. A SwiftUI `DragGesture` that runs beside the scroll view's pan sometimes took the touch
/// when the first move was already past its minimum distance, and the dashboard did not scroll (#1253). Before iOS 18 the
/// `DragGesture` stays.
private struct SwipeGesture: ViewModifier {
    @GestureState var drag: CGFloat
    @Binding var pan: CGFloat
    let onEnd: (CGFloat) -> Void

    init(drag: GestureState<CGFloat>, pan: Binding<CGFloat>, onEnd: @escaping (CGFloat) -> Void) {
        self._drag = drag
        self._pan = pan
        self.onEnd = onEnd
    }

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.gesture(DashboardSwipeRecognizer(pan: $pan, onEnd: onEnd))
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 16)
                    .updating($drag) { value, state, _ in
                        if DashboardSwipeDirection.isHorizontal(value.translation.width, value.translation.height) { state = value.translation.width }
                    }
                    .onEnded { value in
                        guard DashboardSwipeDirection.isHorizontal(value.translation.width, value.translation.height) else { return }
                        onEnd(value.translation.width)
                    }
            )
        }
    }
}

@available(iOS 18, *)
private struct DashboardSwipeRecognizer: UIGestureRecognizerRepresentable {
    @Binding var pan: CGFloat
    let onEnd: (CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        // `slop` adds the movement made before the pan began, so the row follows the finger as far as `DragGesture` does.
        let travel = recognizer.translation(in: recognizer.view).x + context.coordinator.slop
        switch recognizer.state {
        case .began, .changed: pan = travel
        // The finger's travel alone is near the open threshold for a short quick swipe (the UI test's swipe ends 41 to 60 pt in, and
        // the threshold is 38 pt), and it flaked. The decision looks 0.1 s ahead, as a swipe action does.
        case .ended: onEnd(travel + recognizer.velocity(in: recognizer.view).x * 0.1)
        default: withAnimation(.easeOut(duration: 0.15)) { pan = 0 }
        }
    }

    /// Lets the pan begin for a horizontal movement only, and run beside the scroll view's own pan.
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// The horizontal distance the finger moved before the pan began.
        var slop: CGFloat = 0

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let move = pan.translation(in: pan.view)
            let speed = pan.velocity(in: pan.view)
            slop = move.x
            return move == .zero ? DashboardSwipeDirection.isHorizontal(speed.x, speed.y) : DashboardSwipeDirection.isHorizontal(move.x, move.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#endif
