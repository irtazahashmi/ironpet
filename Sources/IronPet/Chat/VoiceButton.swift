import AppKit
import IronPetKit
import SwiftUI

/// The one voice button of the chat input: Dictate (a voice note) or Voice mode (a spoken conversation). A tap does what it shows,
/// a two-finger horizontal swipe on the trackpad switches it, and the right-click menu offers both for a mouse. While voice mode
/// runs it is the red Stop button, and a swipe does nothing.
struct VoiceButton: View {
    @ObservedObject var session: ChatViewModel

    private var mode: VoiceButtonMode { session.spokenActive ? .voiceMode : session.voiceButtonMode }

    var body: some View {
        Button {
            switch mode {
            case .dictate: session.voice.start()
            case .voiceMode: session.toggleSpoken()
            }
        } label: {
            if session.spokenActive {
                Image(systemName: SharedSymbols.stop)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: GlassCircleButtonStyle.size, height: GlassCircleButtonStyle.size)
                    .tintedCircle(.red)
            } else {
                Image(systemName: mode.symbol)
                    .id(mode)
                    .transition(.push(from: .trailing))
            }
        }
        .buttonStyle(GlassCircleButtonStyle())
        .clipShape(Circle())
        .animation(.easeOut(duration: 0.18), value: mode)
        .background(TrackpadSwipe { session.switchVoiceButton() })
        .contextMenu {
            Button { session.chooseVoiceButton(.dictate) } label: { Label("Dictate", systemImage: VoiceButtonMode.dictate.symbol) }
            Button { session.chooseVoiceButton(.voiceMode) } label: { Label("Voice mode", systemImage: VoiceButtonMode.voiceMode.symbol) }
        }
        .help(mode == .dictate ? "Record a voice note. Swipe with two fingers to switch to voice mode" : session.spokenActive ? "End voice mode" : "Start voice mode. Swipe with two fingers to switch to dictation")
        .accessibilityLabel(session.spokenActive ? "End voice mode" : mode.label)
        .accessibilityAction(named: Text(mode.switchActionName)) { session.switchVoiceButton() }
        .accessibilityIdentifier("voice-button")
    }
}

/// Reports a two-finger horizontal swipe made with the pointer over this view. It watches scroll events instead of covering the
/// button, so clicks and the context menu still reach the button.
private struct TrackpadSwipe: NSViewRepresentable {
    let onSwipe: () -> Void

    func makeNSView(context: Context) -> Monitor { Monitor() }

    func updateNSView(_ view: Monitor, context: Context) { view.onSwipe = onSwipe }

    final class Monitor: NSView {
        var onSwipe: () -> Void = {}
        private var token: Any?
        private var tracker = HorizontalSwipeTracker()
        private var tracking = false

        override func viewDidMoveToWindow() {
            if let token { NSEvent.removeMonitor(token) }
            token = nil
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.handle(event)
                return event
            }
        }

        deinit { if let token { NSEvent.removeMonitor(token) } }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func handle(_ event: NSEvent) {
            // A mouse wheel has no phase. Only a trackpad gesture begins and ends.
            guard event.phase != [] || event.momentumPhase != [] else { return }
            if event.phase.contains(.began) {
                let point = convert(event.locationInWindow, from: nil)
                tracking = event.window === window && bounds.contains(point)
                tracker = HorizontalSwipeTracker()
            }
            guard tracking else { return }
            if event.phase.contains(.changed) || event.phase.contains(.began) {
                tracker.add(dx: Double(event.scrollingDeltaX), dy: Double(event.scrollingDeltaY))
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                tracking = false
                if tracker.finish() { onSwipe() }
            }
        }
    }
}
