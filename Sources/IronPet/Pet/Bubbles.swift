import AppKit
import enum IronPetKit.SharedSymbols
import Combine
import IronPetCore
import SwiftUI

extension BubbleTint {
    var color: Color {
        switch self {
        case .accent: return .accentColor
        case .orange: return .orange
        case .blue: return .blue
        case .green: return .green
        case .red: return .red
        case .cyan: return .cyan
        case .indigo: return .indigo
        case .secondary: return .secondary
        }
    }
}

struct BubbleStackView: View {
    @ObservedObject var api: BubblesAPI
    @ObservedObject var filter: BubbleFilter
    /// The meeting controller a `.meeting` bubble draws. A closure, since the app creates it after the panel.
    var meetings: () -> MeetingsAPI? = { nil }
    static let padding: CGFloat = 14
    static let tailFromBottom: CGFloat = padding + 20

    var body: some View {
        let shown = api.bubbles.filter { !filter.hidden.contains($0.id) }
        let alignment: HorizontalAlignment = api.anchoredToMenuBar ? .trailing : (api.petOnLeft ? .leading : .trailing)
        let insertionAnchor: UnitPoint = api.anchoredToMenuBar ? .top : (api.petOnLeft ? .bottomLeading : .bottomTrailing)
        VStack(alignment: alignment, spacing: 8) {
            ForEach(shown) { bubble in
                let tail: HorizontalEdge? = api.anchoredToMenuBar ? nil
                    : (bubble.id == shown.last?.id ? (api.petOnLeft ? .leading : .trailing) : nil)
                BubbleView(bubble: bubble, tail: tail, api: api, meetings: meetings)
                    .transition(.asymmetric(insertion: .scale(scale: 0.85, anchor: insertionAnchor)
                                                .combined(with: .opacity),
                                            removal: .opacity))
            }
        }
        .padding(Self.padding)
        .animation(.spring(duration: 0.3, bounce: 0.25), value: shown.map(\.id))
        .onHover { api.setHovering($0) }
    }
}

/// The meeting bubble. It watches the meeting itself, to show the hide button only in phases that have no × of their own.
private struct MeetingBubbleContent<Close: View>: View {
    @ObservedObject var controller: MeetingsAPI
    let closeButton: Close

    var body: some View {
        MeetingView(controller: controller, embedded: true).overlay(alignment: .topTrailing) {
            // While recording, the header's × ends the recording, so a second one would be ambiguous.
            if controller.phase != .recording { closeButton }
        }
    }
}

private struct BubbleView: View {
    let bubble: Bubble
    let tail: HorizontalEdge?
    let api: BubblesAPI
    let meetings: () -> MeetingsAPI?
    @State private var hovering = false

    private func dismiss() { try? api.dismiss(bubble.id) }

    var body: some View {
        Group {
            if bubble.contentKind == .meeting, let controller = meetings() {
                MeetingBubbleContent(controller: controller, closeButton: closeButton)
            } else {
                standard
            }
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
        .background(BubbleShape(tail: tail).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(BubbleShape(tail: tail).stroke(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
        .contentShape(Rectangle())
        .onTapGesture {
            guard bubble.tappable else { return }
            try? api.press(PressBubbleRequest(bubble: bubble.id))
        }
        .onHover { hovering = $0 }
    }

    private var closeButton: some View {
        Button(action: dismiss) {
            Image(systemName: SharedSymbols.deny).font(.system(size: 9, weight: .bold)).frame(width: 16, height: 16)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .opacity(hovering ? 1 : 0)
        .help("Hide")
    }

    private var standard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: bubble.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(bubble.tint.color)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(bubble.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button(action: dismiss) {
                        Image(systemName: SharedSymbols.deny).font(.system(size: 9, weight: .bold)).frame(width: 16, height: 16)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .opacity(hovering ? 1 : 0)
                    .help("Close")
                }
                if let subtitle = bubble.subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if !bubble.lines.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(bubble.lines) { line in lineButton(line) }
                    }
                    .padding(.top, 3)
                } else if let text = bubble.body, !text.isEmpty {
                    Text(text)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !bubble.actions.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(bubble.actions) { action in button(action) }
                    }
                    .controlSize(.small)
                    .padding(.top, 5)
                }
            }
        }
    }

    private func lineButton(_ line: Bubble.Line) -> some View {
        Button {
            try? api.press(PressBubbleRequest(bubble: bubble.id, line: line.id))
        } label: {
            HStack(spacing: 7) {
                Image(systemName: line.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(line.tint.color)
                    .frame(width: 14)
                Text(line.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: SharedSymbols.chevron)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(line.text)
        .help(line.text)
    }

    @ViewBuilder private func button(_ action: Bubble.Action) -> some View {
        let run: () -> Void = { try? api.press(PressBubbleRequest(bubble: bubble.id, action: action.id)) }
        switch action.style {
        case .primary: Button(action.title, action: run).buttonStyle(.borderedProminent)
        case .destructive: Button(action.title, role: .destructive, action: run).buttonStyle(.bordered)
        case .normal: Button(action.title, action: run).buttonStyle(.bordered)
        }
    }
}

/// Rounded rectangle with a small tail near the bottom of one side, pointing at the pet.
private struct BubbleShape: Shape {
    let tail: HorizontalEdge?

    func path(in rect: CGRect) -> Path {
        let body = Path(roundedRect: rect, cornerRadius: 14)
        guard let tail else { return body }
        let tipY = rect.maxY - 20
        var t = Path()
        if tail == .leading {
            t.move(to: CGPoint(x: rect.minX + 1, y: tipY - 9))
            t.addLine(to: CGPoint(x: rect.minX - 9, y: tipY))
            t.addLine(to: CGPoint(x: rect.minX + 1, y: tipY + 7))
        } else {
            t.move(to: CGPoint(x: rect.maxX - 1, y: tipY - 9))
            t.addLine(to: CGPoint(x: rect.maxX + 9, y: tipY))
            t.addLine(to: CGPoint(x: rect.maxX - 1, y: tipY + 7))
        }
        t.closeSubpath()
        return body.union(t)
    }
}
