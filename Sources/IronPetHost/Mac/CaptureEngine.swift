import AVFoundation
import IronPetCore

/// The slice of AVAudioEngine that `MicrophoneSource` needs, so tests can fake the engine and its notifications.
package protocol CaptureEngine: AnyObject {
    /// Called when the engine reports that the audio hardware configuration changed. AVAudioEngine has stopped itself by then.
    var onConfigurationChange: (@Sendable () -> Void)? { get set }
    /// Installs a tap on the input at the input's current format and returns that format.
    func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat
    func removeTap()
    /// Drops cached graph state before a restart, so the next `installTap` reads the new hardware format.
    func reset()
    func start() throws
    func stop()
}

/// Time for `MicrophoneSource`'s debounce and watchdog. Work runs on one serial queue, so restarts never overlap.
package protocol CaptureClock: AnyObject {
    var now: TimeInterval { get }
    /// Runs `work` once after `delay`. The returned closure cancels it.
    func after(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void
    /// Runs `work` every `interval`. The returned closure cancels it.
    func every(_ interval: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void
}

package final class DispatchCaptureClock: CaptureClock {
    private let queue: DispatchQueue

    package init(queue: DispatchQueue = DispatchQueue(label: "ironpet.capture-clock")) {
        self.queue = queue
    }

    package var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    package func after(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void {
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    package func every(_ interval: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler(handler: work)
        timer.resume()
        return { timer.cancel() }
    }
}

package final class AVCaptureEngine: CaptureEngine, @unchecked Sendable {
    package var onConfigurationChange: (@Sendable () -> Void)?
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?

    package init() {
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.onConfigurationChange?() }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    package func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        try catchingObjCException {
            let input = engine.inputNode
            // The hardware format. `outputFormat` can still describe the previous device after a configuration change.
            let format = input.inputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceError.noInput }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in handler(buffer) }
            return format
        }
    }

    package func removeTap() {
        try? catchingObjCException { engine.inputNode.removeTap(onBus: 0) }
    }

    package func reset() {
        try? catchingObjCException { engine.reset() }
    }

    package func start() throws {
        try catchingObjCException {
            engine.prepare()
            try engine.start()
        }
    }

    package func stop() {
        try? catchingObjCException { engine.stop() }
    }
}
