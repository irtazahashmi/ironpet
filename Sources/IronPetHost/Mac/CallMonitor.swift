import CoreAudio
import Foundation
import IronPetCore
import IronPetKit

/// Watches Core Audio for processes capturing input, without ever calling it on the main thread.
///
/// Core Audio tells the monitor when the process list or a process's running-input flag changes (`AudioChangeSource`), and a
/// change starts a read. While nothing holds the microphone that is the only trigger, plus a safety read every
/// 30 seconds (times the power multiplier). While a process holds the microphone, or the detector still counts a call,
/// it reads every 2 seconds so the detector's debounce keeps ticking; that rate is never stretched. Without a change
/// source, or when its listeners did not install, it reads every 2 seconds times the power multiplier.
///
/// Every Core Audio read is a round trip to coreaudiod, which can stall for seconds. The reads run on a private serial
/// queue. A poll is skipped while the previous one is still running. A read slower than `slowThreshold` makes the next
/// polls wait, with the wait doubling up to `maxBackoff`, and is logged once per slow streak.
@MainActor
package final class CallMonitor {
    package let detector: CallDetector
    private let query: @Sendable () -> [MicClient]
    private let changes: AudioChangeSource?
    private let uptime: () -> TimeInterval
    private let slowThreshold: TimeInterval
    private let maxBackoff: TimeInterval
    private let power: PowerState
    private let clock: JobClock
    private let queue = DispatchQueue(label: "ironpet.call-monitor", qos: .utility)
    /// The read every 2 seconds while a call is possible. Not stretched.
    private var active: RepeatingJob?
    /// The read while idle: the safety read, or the whole polling when no change source works.
    private var idle: RepeatingJob?
    private var listening = false
    private var inFlight = false
    /// Core Audio reported a change while a read was running, so that read may predate it.
    private var changedDuringRead = false
    private var backoff: TimeInterval = 0
    private var notBefore: TimeInterval = 0
    private var snapshot: [MicClient] = []
    private var loggedSlow = false
    /// Called on the main actor after each finished read. Tests use it to wait.
    package var onPolled: (() -> Void)?

    /// With neither `query` nor `changes`, reads Core Audio and listens to it.
    package init(detector: CallDetector, slowThreshold: TimeInterval = 2,
         maxBackoff: TimeInterval = 60, power: PowerState? = nil, clock: JobClock? = nil,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         query: (@Sendable () -> [MicClient])? = nil, changes: AudioChangeSource? = nil) {
        self.detector = detector
        self.slowThreshold = slowThreshold
        self.maxBackoff = maxBackoff
        self.power = power ?? .shared
        self.clock = clock ?? TimerClock()
        self.uptime = uptime
        if query == nil, changes == nil {
            let reader = CoreAudioReader()
            self.query = reader.read
            self.changes = reader
        } else {
            self.query = query ?? { [] }
            self.changes = changes
        }
        // The detector reads the last snapshot, so its own tick never touches Core Audio.
        detector.source = { [unowned self] in snapshot }
    }

    package var isRunning: Bool { idle?.isRunning == true }

    package func start() {
        guard !isRunning else { return }
        listening = changes?.observe { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.changed() } }
        } ?? false
        let idle = RepeatingJob(listening ? BackgroundJobs.callSafetyRead : BackgroundJobs.callPollRead, power: power, clock: clock) { [weak self] in self?.poll() }
        self.idle = idle
        active = RepeatingJob(BackgroundJobs.callActiveRead, power: power, clock: clock) { [weak self] in self?.poll() }
        idle.start()
        poll()
    }

    package func stop() {
        idle?.stop()
        active?.stop()
        idle = nil
        active = nil
        changes?.stopObserving()
        listening = false
        changedDuringRead = false
        detector.reset()
    }

    /// A call is possible: a process holds the microphone, or the detector has not yet seen it let go.
    private var busy: Bool { !snapshot.isEmpty || !detector.activeApps.isEmpty }

    /// Core Audio reported a change. A read already running may have started before it, so one more follows.
    private func changed() {
        guard idle != nil else { return }
        if inFlight { changedDuringRead = true }
        poll()
    }

    /// Starts one background read unless one is running or a backoff is in effect.
    package func poll() {
        guard !inFlight, uptime() >= notBefore else { return }
        inFlight = true
        let started = uptime()
        let query = self.query
        queue.async { [weak self] in
            let result = query()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finish(result, started: started) }
            }
        }
    }

    private func finish(_ result: [MicClient], started: TimeInterval) {
        inFlight = false
        defer { if changedDuringRead { changedDuringRead = false; if idle != nil { poll() } } }
        let took = uptime() - started
        if took > slowThreshold {
            backoff = min(max(backoff * 2, slowThreshold * 2), maxBackoff)
            notBefore = uptime() + backoff
            if !loggedSlow {
                loggedSlow = true
                NSLog("ironpet: Core Audio call query took %.1fs, backing off", took)
            }
        } else {
            backoff = 0
            notBefore = 0
            loggedSlow = false
        }
        snapshot = result
        detector.tick()
        if idle != nil {
            if busy { active?.start() } else { active?.stop() }
        }
        onPolled?()
    }
}

/// Tells the monitor when a process starts or stops capturing input, so it need not read on a short timer.
package protocol AudioChangeSource: AnyObject, Sendable {
    /// Calls `handler`, on any thread, after the process list or a running-input flag changed. False when it cannot listen.
    func observe(_ handler: @escaping @Sendable () -> Void) -> Bool
    func stopObserving()
}

/// Reads the process objects from Core Audio (macOS 14.2+). Only call `read` from one queue at a time.
/// A process object's PID and bundle ID never change, so they are read once and cached.
package final class CoreAudioReader: @unchecked Sendable, AudioChangeSource { // `read` runs on one queue; the listener state is guarded by `lock`
    private var identities: [AudioObjectID: MicClient] = [:]
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var listenerQueue: DispatchQueue?
    private var processListener: AudioObjectPropertyListenerBlock?
    /// The process objects whose running-input flag is listened to.
    private var watched: Set<AudioObjectID> = []
    private var inputListener: AudioObjectPropertyListenerBlock?

    /// Listens to the process list. `read` adds a listener for each process it sees. Returns false when Core Audio refuses.
    package func observe(_ handler: @escaping @Sendable () -> Void) -> Bool {
        stopObserving()
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
        let queue = DispatchQueue(label: "ironpet.call-monitor.listener", qos: .utility)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.fire() }
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr else {
            self.handler = nil
            return false
        }
        listenerQueue = queue
        processListener = block
        inputListener = { [weak self] _, _ in self?.fire() }
        return true
    }

    package func stopObserving() {
        lock.lock()
        let removal = takeListeners()
        lock.unlock()
        removal()
    }

    /// Clears the listener state and returns the closure that removes the listeners from Core Audio. The caller runs it after
    /// releasing `lock`, because a listener block takes `lock` in `fire` and Core Audio may wait for running blocks.
    private func takeListeners() -> () -> Void {
        let queue = listenerQueue, block = processListener, input = inputListener, objects = watched
        watched = []
        listenerQueue = nil
        processListener = nil
        inputListener = nil
        handler = nil
        guard let queue, let block else { return {} }
        return {
            var address = Self.address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            guard let input else { return }
            var inputAddress = Self.address(kAudioProcessPropertyIsRunningInput)
            for object in objects { AudioObjectRemovePropertyListenerBlock(object, &inputAddress, queue, input) }
        }
    }

    private func fire() {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?()
    }

    /// Keeps one running-input listener per process object in `objects`.
    private func syncInputListeners(_ objects: [AudioObjectID]) {
        lock.lock()
        guard let queue = listenerQueue, let block = inputListener else { lock.unlock(); return }
        let current = Set(objects)
        let removed = watched.subtracting(current), added = current.subtracting(watched)
        watched = current
        lock.unlock()
        var address = Self.address(kAudioProcessPropertyIsRunningInput)
        for object in removed { AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) }
        for object in added { _ = AudioObjectAddPropertyListenerBlock(object, &address, queue, block) }
        // `stopObserving` may have run in between. Then nothing tracks these listeners, so remove them again.
        lock.lock()
        let stale = listenerQueue !== queue
        lock.unlock()
        if stale { for object in added { AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) } }
    }

    /// Every process object that currently has input running.
    package func read() -> [MicClient] {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        identities = identities.filter { objects.contains($0.key) }
        syncInputListeners(objects)
        return objects.compactMap { object in
            guard Self.uint32(object, kAudioProcessPropertyIsRunningInput) == 1 else { return nil }
            if let known = identities[object] { return known }
            guard let pid = Self.int32(object, kAudioProcessPropertyPID) else { return nil }
            let client = MicClient(pid: pid, bundleID: Self.string(object, kAudioProcessPropertyBundleID) ?? "")
            identities[object] = client
            return client
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func int32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int32? {
        var address = address(selector)
        var value: Int32 = 0
        var size = UInt32(MemoryLayout<Int32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
