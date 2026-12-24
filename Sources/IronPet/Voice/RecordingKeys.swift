import Carbon
import Combine
import IronPetCore

/// Enter and Esc as global shortcuts, held only while a voice note is recording: Enter stops and transcribes, Esc
/// cancels. They follow `VoiceController.phase`, so every way a recording can end (stop, cancel, a microphone
/// failure, the length cap, voice notes switched off) gives the keys back to the other apps.
@MainActor
final class RecordingKeys {
    /// Registers a key with the given Carbon modifiers. The returned object unregisters the key when it is released.
    typealias Registrar = (_ keyCode: Int, _ modifiers: Int, _ id: UInt32, _ handler: @escaping () -> Void) -> AnyObject?

    static let defaultRegistrar: Registrar = { keyCode, modifiers, id, handler in
        let hotKey = HotKey(keyCode: keyCode, modifiers: modifiers, id: id) { MainActor.assumeIsolated { handler() } }
        return hotKey.isRegistered ? hotKey : nil
    }

    private let register: Registrar
    /// The voice shortcut's modifiers. Carbon matches modifiers exactly, so while they are still held (hold to talk)
    /// plain Enter and Esc would not fire; the same keys are also registered with them.
    private let heldModifiers: () -> Int
    /// The keys that stop and cancel, from the catalogue. nil leaves that action without a key.
    private let keys: () -> (stop: Shortcut?, cancel: Shortcut?)
    private var held: [AnyObject] = []
    private var subscription: AnyCancellable?

    /// Whether the keys are registered right now.
    var isActive: Bool { !held.isEmpty }

    init(voice: VoiceController, heldModifiers: @escaping () -> Int = { 0 },
         keys: @escaping () -> (stop: Shortcut?, cancel: Shortcut?) = RecordingKeys.catalogueKeys,
         register: @escaping Registrar = RecordingKeys.defaultRegistrar) {
        self.register = register
        self.keys = keys
        self.heldModifiers = heldModifiers
        subscription = voice.$phase.sink { [weak self, weak voice] phase in
            guard let self, let voice else { return }
            if phase == .recording || phase == .opening { self.hold(voice) } else { self.release() }
        }
    }

    /// Stop and cancel as `Settings → Keyboard shortcuts` has them: Return and Esc unless the user changed them.
    static let catalogueKeys: () -> (stop: Shortcut?, cancel: Shortcut?) = {
        let config = SettingsAPI.live.config
        return (KeyboardShortcuts.combo(for: "listening.stopVoiceNote", in: config)?.carbon,
                KeyboardShortcuts.combo(for: "listening.cancelVoiceNote", in: config)?.carbon)
    }

    private func hold(_ voice: VoiceController) {
        guard held.isEmpty else { return }
        let (stop, cancel) = keys()
        var registrations: [(Int, Int, UInt32, () -> Void)] = []
        if let stop { registrations.append((stop.keyCode, stop.modifiers, 6, { [weak voice] in voice?.stop() })) }
        if let cancel { registrations.append((cancel.keyCode, cancel.modifiers, 7, { [weak voice] in voice?.cancel() })) }
        // Carbon matches modifiers exactly, so while the voice shortcut's are still held (hold to talk) the same keys count with them.
        let modifiers = heldModifiers()
        if modifiers != 0 {
            if let stop { registrations.append((stop.keyCode, stop.modifiers | modifiers, 8, { [weak voice] in voice?.stop() })) }
            if let cancel { registrations.append((cancel.keyCode, cancel.modifiers | modifiers, 9, { [weak voice] in voice?.cancel() })) }
        }
        held = registrations.compactMap { register($0.0, $0.1, $0.2, $0.3) }
    }

    private func release() {
        held = []
    }
}
