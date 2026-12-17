import AppKit
import IronPetCore

/// Plays a system sound and records the time, so the microphone does not take ironpet's own Pop or Tink for a snap.
enum OwnSound {
    static func play(_ name: String) {
        DesktopOwnSound.shared.played()
        NSSound(named: name)?.play()
    }
}
