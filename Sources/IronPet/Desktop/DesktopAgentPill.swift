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

    var flame: DesktopFlame { DesktopLantern.flame(presence: presence, micOpen: micOpen, level: level) }

    var capsule: DesktopCapsule {
        DesktopCapsule.make(presence: presence, title: title, detail: detail, heard: heard, micOpen: micOpen, correction: correction, countdown: countdown,
                            canRetry: false)
    }
    var onYes: () -> Void = {}
    var onNo: () -> Void = {}
    var onStop: () -> Void = {}
    var onSettings: () -> Void = {}
    var onResume: () -> Void = {}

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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 2) {
                    Text(capsule.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    detail
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            if let countdown = capsule.countdown {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.1))
                        Capsule().fill(Color.orange).frame(width: proxy.size.width * min(1, max(0, 1 - countdown)))
                    }
                }
                .frame(height: 3)
            }
            if let row = capsule.micRow {
                Divider().opacity(0.5)
                HStack(spacing: 6) {
                    Image(systemName: SharedSymbols.microphoneActive).font(.system(size: 11)).foregroundStyle(Color.orange)
                    Text(row).font(.system(size: 11)).foregroundStyle(capsule.micHeard ? Color.primary : Color.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "flame.fill").font(.system(size: 9 + 6 * model.level)).foregroundStyle(Color.orange)
                        .opacity(model.micOpen ? 1 : 0.3)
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

    private var icon: some View {
        let name: String, color: Color
        switch capsule.icon {
        case .flame: (name, color) = ("flame.fill", .orange)
        case .check: (name, color) = ("checkmark", .green)
        case .blue: (name, color) = ("flame.fill", .blue)
        case .warning: (name, color) = ("exclamationmark.triangle.fill", .red)
        }
        return Image(systemName: name).font(.system(size: 13, weight: .semibold)).foregroundStyle(color)
            .frame(width: 28, height: 28).background(Color.primary.opacity(0.08), in: Circle()).accessibilityHidden(true)
    }

    @ViewBuilder private var detail: some View {
        if let fix = capsule.correction {
            (Text(fix.struck).strikethrough().foregroundColor(.secondary) + Text(" ") + Text(fix.inserted).bold().foregroundColor(.orange))
                .font(.system(size: 11))
        } else if !capsule.detail.isEmpty {
            Text(capsule.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).truncationMode(.head)
        }
    }

    @ViewBuilder private var trailing: some View {
        if model.offersSettings {
            Button("Open Settings", action: model.onSettings).controlSize(.small)
        } else if !capsule.buttons.isEmpty {
            HStack(spacing: 6) {
                ForEach(capsule.buttons, id: \.title) { button in
                    Button(button.title) { action(for: button) }.controlSize(.small).buttonStyle(.bordered)
                        .tint(button.role == .stop ? .red : button.role == .primary ? .orange : nil)
                }
            }
        } else if capsule.showsStop {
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
    }

    private func action(for button: DesktopCapsule.Button) {
        switch (button.title, model.mode) {
        case ("Yes", _): model.onYes()
        case ("No", _): model.onNo()
        case ("Carry on", _): model.onResume()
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
