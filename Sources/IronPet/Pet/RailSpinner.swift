import AppKit
import IronPetCore
import SwiftUI

/// What the icon-only sidebar draws in the upper right corner of a pet's icon.
enum RailMark: Equatable {
    case none, spinner, dot

    init(for state: PetRowState) {
        switch state {
        case .none: self = .none
        case .working: self = .spinner
        case .attention: self = .dot
        }
    }
}

/// Where the rail's marks sit in a 40 x 38 pt icon. The spinner takes the attention dot's place, so both use one frame.
/// Frames are in the icon's own coordinates, with y growing downward like SwiftUI.
enum RailMarkMetrics {
    static let iconSize = CGSize(width: 40, height: 38)
    static let faceSize: CGFloat = 21
    /// The face's middle (eyes, nose, mouth) is its rect inset by this much on every side.
    static let faceInset: CGFloat = 5
    static let markSize: CGFloat = 9
    /// The offset from the icon's top trailing corner.
    static let offset = CGSize(width: -2, height: 3)

    static var iconBounds: CGRect { CGRect(origin: .zero, size: iconSize) }

    static var dotFrame: CGRect {
        CGRect(x: iconSize.width - markSize + offset.width, y: offset.height, width: markSize, height: markSize)
    }

    static var spinnerFrame: CGRect { dotFrame }

    static var faceCore: CGRect {
        CGRect(x: (iconSize.width - faceSize) / 2, y: (iconSize.height - faceSize) / 2, width: faceSize, height: faceSize)
            .insetBy(dx: faceInset, dy: faceInset)
    }
}

/// A ring open on its upper left quarter that turns, drawn by Core Animation so SwiftUI never re-evaluates for a frame.
/// With Reduce Motion it holds still and pulses its opacity instead.
struct RailSpinner: NSViewRepresentable {
    func makeNSView(context: Context) -> SpinnerView { SpinnerView() }
    func updateNSView(_ view: SpinnerView, context: Context) {}

    final class SpinnerView: NSView {
        static let cycle: CFTimeInterval = 0.9
        static let reducedMotionCycle: CFTimeInterval = 2.6
        static let animationKey = "spin"
        static let lineWidth: CGFloat = 1.6

        let arc = CAShapeLayer()
        private var occlusionObserver: NSObjectProtocol?
        /// Tests set this to exercise the Reduce Motion path.
        var reduceMotionOverride: Bool?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            arc.fillColor = nil
            arc.lineWidth = Self.lineWidth
            arc.lineCap = .round
            arc.strokeColor = NSColor.secondaryLabelColor.cgColor
            layer?.addSublayer(arc)
            setAccessibilityRole(.progressIndicator)
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit { if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) } }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityLabel() -> String? { "Working" }

        var reduceMotion: Bool { reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

        /// The turn, or with Reduce Motion the opacity pulse.
        static func animation(reduceMotion: Bool) -> CAAnimation {
            if reduceMotion {
                let pulse = CAKeyframeAnimation(keyPath: "opacity")
                pulse.values = [0.35, 1, 0.35]
                pulse.keyTimes = [0, 0.5, 1]
                pulse.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
                pulse.duration = reducedMotionCycle
                pulse.repeatCount = .infinity
                pulse.isRemovedOnCompletion = false
                return pulse
            }
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = -2 * Double.pi
            turn.duration = cycle
            turn.repeatCount = .infinity
            turn.isRemovedOnCompletion = false
            return turn
        }

        /// Removes any old animation and adds a fresh one, so a re-hosted view never has a stale or doubled one.
        func installAnimations() {
            arc.removeAnimation(forKey: Self.animationKey)
            arc.add(Self.animation(reduceMotion: reduceMotion), forKey: Self.animationKey)
        }

        private func removeAnimations() { arc.removeAnimation(forKey: Self.animationKey) }

        private var isOnScreen: Bool { window?.occlusionState.contains(.visible) ?? false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            guard let window else { removeAnimations(); return }
            installAnimations()
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                // Safe: the observer was registered with queue: .main, so this closure already runs on the main thread.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.isOnScreen { self.installAnimations() } else { self.removeAnimations() }
                }
            }
        }

        override func layout() {
            super.layout()
            let side = min(bounds.width, bounds.height)
            let radius = (side - Self.lineWidth) / 2
            arc.bounds = bounds
            arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
            let path = CGMutablePath()
            // Three quarters of a circle from the top, clockwise to the left, like agent-spinner.svg.
            path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: radius, startAngle: .pi / 2,
                        endAngle: .pi, clockwise: true)
            arc.path = path
        }

        override func viewDidChangeEffectiveAppearance() {
            arc.strokeColor = NSColor.secondaryLabelColor.cgColor
        }
    }
}
