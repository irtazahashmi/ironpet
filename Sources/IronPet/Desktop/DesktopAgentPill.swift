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

struct DesktopAgentPillView: View {
    @ObservedObject var model: DesktopAgentPillModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: model.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(model.mode == .listening ? Color.red : model.mode == .failed ? Color.orange : Color.accentColor)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                if !model.detail.isEmpty {
                    Text(model.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.micOpen {
                Image(systemName: SharedSymbols.microphoneActive)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.red)
                    .help("The microphone is open. Say what to change, or press Esc to close it.")
                    .accessibilityLabel("Microphone open")
            }
            if model.mode == .asking {
                Button("Yes", action: model.onYes).controlSize(.small)
                Button("No", action: model.onNo).controlSize(.small)
            } else if model.offersSettings {
                Button("Open Settings", action: model.onSettings).controlSize(.small)
            } else if model.micOpen || (model.mode != .finished && model.mode != .failed) {
                Button(action: model.onStop) {
                    Image(systemName: SharedSymbols.deny)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Stop (Esc twice)")
                .accessibilityLabel("Stop the desktop agent")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Desktop agent: \(model.title)")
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

    /// Shows the pill above the pet, or below it near the top of the screen. It follows the content, so a longer line grows it.
    func present(near pet: CGRect) {
        hideTask?.cancel()
        let size = host.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(pet) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        var origin = CGPoint(x: pet.midX - size.width / 2, y: pet.maxY + 6)
        if origin.y + size.height > screen.maxY { origin.y = pet.minY - size.height - 6 }
        origin.x = min(max(origin.x, screen.minX + 8), screen.maxX - size.width - 8)
        origin.y = min(max(origin.y, screen.minY + 8), screen.maxY - size.height - 8)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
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
