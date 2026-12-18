import Foundation

/// How the helper's avatar looks while the model thinks: it pulses in place. Only the opacity changes, so the avatar never leaves its
/// resting spot, the x stays where the pointer finds it, and the motion is the same with Reduce Motion on (an opacity change is not motion).
package enum DesktopThinkingMotion {
    /// Seconds for one pulse.
    package static let period = 1.6
    /// The lowest opacity, at the middle of a period.
    package static let lowest = 0.8

    /// The sprite's opacity `t` seconds after the thinking look began: 1.0 at t = 0 and at every multiple of the period, `lowest` halfway.
    package static func pulseOpacity(t: Double) -> Double {
        let phase = (t / period).truncatingRemainder(dividingBy: 1)
        let wave = 0.5 + 0.5 * cos(2 * Double.pi * phase)
        return lowest + (1 - lowest) * wave
    }

    /// The pulse has no translation and no scale.
    package static func offset(t: Double) -> (x: Double, y: Double) { (0, 0) }
    package static func scale(t: Double) -> Double { 1 }
}
