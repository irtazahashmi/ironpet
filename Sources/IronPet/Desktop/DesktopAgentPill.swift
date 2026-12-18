import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// What the desktop agent's pill shows.
@MainActor
final class DesktopAgentPillModel: ObservableObject {
    enum Mode: Equatable { case listening, working, paused, asking, finished, failed }

    @Published var mode: Mode = .listening
    @Published var title = ""
    @Published var detail = ""
    /// A button that opens Settings, shown when the model key is missing.
    @Published var offersSettings = false
    /// The microphone is open for a follow-up. Shown as a red microphone for as long as it is.
    @Published var micOpen = false
    /// What the pet, the lantern and the capsule show. Derived from the mode by the controller.
    @Published var presence: DesktopPresence = .idle
    /// The smoothed microphone level, 0 to 1, while the microphone is open.
    @Published var level: Double = 0
    /// The words the open microphone just heard, shown in the capsule's mic row.
    @Published var heard = ""
    /// A spoken correction of the request, shown as a struck-out word and its replacement.
    @Published var correction: DesktopCapsule.Correction?
    /// How far a question or "Anything else?" has run down, 0 to 1.
    @Published var countdown: Double?

    var flame: DesktopFlame { DesktopLantern.flame(presence: presence, micOpen: micOpen, level: level, modeOn: modeOn) }

    var capsule: DesktopCapsule {
        DesktopCapsule.make(presence: presence, title: title, detail: detail, heard: heard, micOpen: micOpen, correction: correction, countdown: countdown,
                            canRetry: canRetry, yesTitle: title.lowercased().hasPrefix("send") ? "Yes, send" : "Yes", step: step, canResume: canResume)
    }
    var onYes: () -> Void = {}
    var onNo: () -> Void = {}
    var onStop: () -> Void = {}
    var onSettings: () -> Void = {}
    var onResume: () -> Void = {}
    var onRetry: () -> Void = {}
    var onOff: () -> Void = {}
    /// Desktop mode is on: the capsule shows the Off control.
    @Published var modeOn = false
    /// Waiting for the next request: a small capsule.
    @Published var compact = false
    /// A failed request can be run again: it starts from the screen as it is now, and every risky step asks again.
    @Published var canRetry = false
    /// The failed request can go on from where it stopped, so the button says "Continue" and does not start again.
    @Published var canResume = false
    /// The part being worked on ("3 of 8: butter"), or nil for a request with no steps.
    @Published var step: String?
    /// What the last `capture` took (a small picture and a line), or why it took nothing. Cleared when the next request starts.
    @Published var captured: DesktopCapturePreview?

    /// The size a captured picture is drawn at: at most 120 points wide, in proportion.
    static func thumbnailSize(pixelWidth: Double, pixelHeight: Double) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0 else { return .zero }
        let width = min(120, pixelWidth)
        return CGSize(width: width, height: pixelHeight * width / pixelWidth)
    }

    var symbol: String {
        switch mode {
        case .listening: return SharedSymbols.microphoneActive
        case .working: return "cursorarrow.motionlines"
        case .paused: return "pause.circle"
        case .asking: return "questionmark.circle"
        case .finished: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

/// The capsule: one look for every state, light and dark. Only its buttons take clicks.
struct DesktopAgentPillView: View {
    @ObservedObject var model: DesktopAgentPillModel
    @Environment(\.colorScheme) private var scheme

    private var capsule: DesktopCapsule { model.capsule }
    private var yellow: Color { Color(red: 1, green: 0.78, blue: 0.24) }

    var body: some View {
        if model.compact { compactBody } else { fullBody }
    }

    /// Desktop mode waiting for the next request: one line with the flames and the Off control.
    private var compactBody: some View {
        HStack(spacing: 8) {
            Image(systemName: SharedSymbols.microphoneActive).font(.system(size: 11)).foregroundStyle(Color.orange)
            Text(capsule.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            FlameRow(level: model.level, count: 5, size: 12)
            offButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.985), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Desktop agent: \(capsule.title)")
    }

    private var offButton: some View {
        Button(action: model.onOff) {
            Text("Off").font(.system(size: 11, weight: .semibold)).foregroundStyle(.primary)
                .padding(.horizontal, 9).padding(.vertical, 3).background(Color.primary.opacity(0.1), in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Turn desktop mode off (the shortcut or Esc twice also do)")
        .accessibilityLabel("Turn desktop mode off")
    }

    private var fullBody: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 2) {
                    Text(capsule.title).font(.system(size: 13, weight: .semibold)).lineLimit(capsule.titleLines).truncationMode(.tail)
                    detail
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if model.offersSettings {
                    Button("Open Settings", action: model.onSettings).controlSize(.small)
                } else if capsule.showsStop {
                    stop
                }
            }
            if let countdown = capsule.countdown { bar(countdown) }
            if let captured = model.captured { capturedRow(captured) }
            if !capsule.buttons.isEmpty && !model.offersSettings { buttons }
            if let row = capsule.micRow {
                Divider().opacity(0.5)
                HStack(spacing: 6) {
                    Image(systemName: SharedSymbols.microphoneActive).font(.system(size: 11)).foregroundStyle(Color.orange)
                    Text(row).font(.system(size: 11)).foregroundStyle(capsule.micHeard ? Color.primary : Color.secondary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    FlameRow(level: model.micOpen || capsule.presence == .listening ? model.level : 0)
                    if model.modeOn { offButton }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 340)
        .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.985), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Desktop agent: \(capsule.title)")
    }

    /// The picture a capture took with its line, or the line that says why nothing was captured.
    @ViewBuilder private func capturedRow(_ captured: DesktopCapturePreview) -> some View {
        if let data = captured.thumbnail, let image = NSImage(data: data) {
            let rep = image.representations.first
            let size = DesktopAgentPillModel.thumbnailSize(pixelWidth: Double(rep?.pixelsWide ?? Int(image.size.width)),
                                                           pixelHeight: Double(rep?.pixelsHigh ?? Int(image.size.height)))
            HStack(alignment: .center, spacing: 8) {
                Image(nsImage: image).resizable().interpolation(.high).frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
                Text(captured.line).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Captured: \(captured.line)")
        } else {
            Text(captured.line).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3).truncationMode(.tail)
        }
    }

    private func bar(_ countdown: Double) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(LinearGradient(colors: [Color(red: 1, green: 0.85, blue: 0.4), Color(red: 1, green: 0.5, blue: 0.15)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: proxy.size.width * min(1, max(0, 1 - countdown)))
                TwoToneFlame().frame(width: 9, height: 12).offset(x: max(0, proxy.size.width * min(1, max(0, 1 - countdown)) - 5), y: -3)
            }
        }
        .frame(height: 6)
    }

    private var icon: some View {
        Group {
            switch capsule.icon {
            case .flame: TwoToneFlame().frame(width: 13, height: 17)
            case .blue: TwoToneFlame(blue: true).frame(width: 13, height: 17)
            case .check: Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Color.green)
            case .warning: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.red)
            }
        }
        .frame(width: 28, height: 28).background(scheme == .dark ? Color(white: 0.2) : Color.primary.opacity(0.08), in: Circle()).accessibilityHidden(true)
    }

    @ViewBuilder private var detail: some View {
        if let fix = capsule.correction, let parts = fix.parts {
            (Text(parts.before) + Text(fix.struck).strikethrough().foregroundColor(.secondary) + Text(" ")
                + Text(fix.inserted).bold().foregroundColor(scheme == .dark ? yellow : .orange) + Text(parts.after))
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).truncationMode(.tail)
        } else if !capsule.detail.isEmpty {
            Text(capsule.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(capsule.detailLines).truncationMode(.tail)
        }
    }

    private var stop: some View {
        Button(action: model.onStop) {
            HStack(spacing: 4) {
                Image(systemName: "stop.fill").font(.system(size: 8))
                Text("Stop").font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(.white).padding(.horizontal, 9).padding(.vertical, 4).background(Color.red, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Stop (Esc)")
        .accessibilityLabel("Stop the desktop agent")
    }

    /// A full-width row: the main button filled (dark in light mode, yellow in dark mode), the others quiet.
    private var buttons: some View {
        HStack(spacing: 8) {
            ForEach(capsule.buttons, id: \.title) { button in
                Button { action(for: button) } label: {
                    Text(button.title).font(.system(size: 12, weight: .semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                        .foregroundStyle(foreground(button)).background(background(button), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func foreground(_ button: DesktopCapsule.Button) -> Color {
        switch button.role {
        case .primary, .done: return scheme == .dark ? Color(white: 0.1) : .white
        case .stop: return .red
        case .secondary: return .primary
        }
    }

    private func background(_ button: DesktopCapsule.Button) -> Color {
        switch button.role {
        case .primary, .done: return scheme == .dark ? yellow : Color(white: 0.12)
        case .stop: return Color.red.opacity(0.12)
        case .secondary: return Color.primary.opacity(0.09)
        }
    }

    private func action(for button: DesktopCapsule.Button) {
        switch button.title {
        case "Yes", "Yes, send": model.onYes()
        case "No": model.onNo()
        case "Carry on": model.onResume()
        case "Try again", "Continue": model.onRetry()
        default: model.onStop()
        }
    }
}

/// The pill's window: borderless, above other windows and by the pet. It never takes focus, so the app being operated keeps it.
@MainActor
final class DesktopAgentPillPanel {
    let panel: NSPanel
    private let host: NSHostingView<DesktopAgentPillView>
    private var hideTask: Task<Void, Never>?

    init(model: DesktopAgentPillModel) {
        panel = NonKeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        host = NSHostingView(rootView: DesktopAgentPillView(model: model))
        panel.contentView = host
    }

    /// Shows the capsule beside the pet, never over `avoid` (the target's frame, Cocoa coordinates), on the pet's display. It follows the
    /// content, so a longer line grows it.
    func present(near pet: CGRect, avoid: CGRect? = nil) {
        hideTask?.cancel()
        let size = host.fittingSize
        func rect(_ r: CGRect) -> DesktopRect { DesktopRect(x: r.minX, y: r.minY, width: r.width, height: r.height) }
        let frame = DesktopCapsulePlacement.frame(size: (size.width, size.height), pet: rect(pet), target: avoid.map(rect),
                                                  screens: NSScreen.screens.map { rect($0.visibleFrame) })
        panel.setFrame(CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height), display: true)
        panel.sharingType = .none
        panel.orderFrontRegardless()
    }

    /// Hides the pill after `seconds`, unless something shows it again first.
    func dismiss(after seconds: TimeInterval = 0) {
        hideTask?.cancel()
        guard seconds > 0 else { return panel.orderOut(nil) }
        hideTask = Task { [weak panel] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { panel?.orderOut(nil) }
        }
    }

    var isVisible: Bool { panel.isVisible }
}

private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
}
