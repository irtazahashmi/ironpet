import AVFoundation
import Foundation
import os

package enum MicLog {
    private static let logger = Logger(subsystem: "ironpet", category: "microphone")

    /// The error domain and code are marked public. `localizedDescription` alone is redacted to `<private>` in `log show`.
    package static func restartFailed(_ error: Error, attempt: Int, reason: String) {
        let ns = error as NSError
        logger.error("microphone restart failed (\(reason, privacy: .public)), attempt \(attempt, privacy: .public): \(ns.domain, privacy: .public) \(ns.code, privacy: .public) \(ns.localizedDescription, privacy: .public)")
    }

    package static func restarted(reason: String, attempt: Int) {
        logger.notice("microphone restarted (\(reason, privacy: .public)), attempt \(attempt, privacy: .public)")
    }

    package static func gaveUp(_ error: Error) {
        let ns = error as NSError
        logger.error("microphone gave up: \(ns.domain, privacy: .public) \(ns.code, privacy: .public)")
    }
}

extension MicLog {
    /// `microphone open voice note: setup+start 3050 ms, first samples 3120 ms, 1 ch 16000 Hz, main thread no`.
    /// No audio, no text and no device name: only the kind, durations and the buffer format.
    package static func openMessage(kind: String, setupAndStartMs: Int, firstSamplesMs: Int?, channels: Int, rate: Int, mainThread: Bool) -> String {
        let first = firstSamplesMs.map { "\($0) ms" } ?? "none"
        return "microphone open \(kind): setup+start \(setupAndStartMs) ms, first samples \(first), \(channels) ch \(rate) Hz, main thread \(mainThread ? "yes" : "no")"
    }

    /// `microphone borrowed voice note from the wake mic: first samples 12 ms`.
    package static func borrowedMessage(kind: String, firstSamplesMs: Int?) -> String {
        "microphone borrowed \(kind) from the wake mic: first samples \(firstSamplesMs.map { "\($0) ms" } ?? "none")"
    }

    package static func logOpen(_ line: String) { logger.notice("\(line, privacy: .public)") }
}

/// Times one microphone open and logs it once. The clock starts when the caller's `start` (or restart) begins, "setup+start" ends
/// when it returns, and "first samples" is the first tap buffer. A source that stops before any buffer logs `first samples none`.
/// Any thread may call it: `start` runs off the main thread for voice notes, and the tap runs on the audio thread.
package final class MicOpenTimer: @unchecked Sendable {
    private let kind: String
    private let now: () -> TimeInterval
    private let emit: (String) -> Void
    private let mainThread: Bool
    private let lock = NSLock()
    private let began: TimeInterval
    private var returned: TimeInterval?
    private var first: TimeInterval?
    private var format: (channels: Int, rate: Int)?
    private var stopped = false
    private var done = false

    package init(kind: String, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         mainThread: Bool = Thread.isMainThread, emit: @escaping (String) -> Void = MicLog.logOpen) {
        self.kind = kind
        self.now = now
        self.emit = emit
        self.mainThread = mainThread
        began = now()
    }

    package func startReturned() { update { returned = now() } }

    package func firstBuffer(channels: Int, rate: Double) {
        update {
            guard first == nil else { return }
            first = now()
            format = (channels, Int(rate))
        }
    }

    package func sourceStopped() { update { stopped = true } }

    private func update(_ change: () -> Void) {
        lock.lock()
        change()
        var line: String?
        if !done, let returned, first != nil || stopped {
            done = true
            line = MicLog.openMessage(kind: kind, setupAndStartMs: Self.ms(returned - began),
                                      firstSamplesMs: first.map { Self.ms($0 - began) },
                                      channels: format?.channels ?? 0, rate: format?.rate ?? 0, mainThread: mainThread)
        }
        lock.unlock()
        if let line { emit(line) }
    }

    private static func ms(_ seconds: TimeInterval) -> Int { Int((max(0, seconds) * 1000).rounded()) }
}

/// The open timer of whichever open or restart is current, shared with the tap that runs on the audio thread.
package final class MicOpenTracking: @unchecked Sendable {
    private let lock = NSLock()
    private var current: MicOpenTimer?
    private let make: (String) -> MicOpenTimer

    package init(make: @escaping (String) -> MicOpenTimer = { MicOpenTimer(kind: $0) }) { self.make = make }

    package func begin(_ kind: String) {
        let timer = make(kind)
        lock.lock(); current = timer; lock.unlock()
    }

    package func startReturned() { with { $0.startReturned() } }
    package func firstBuffer(_ buffer: AVAudioPCMBuffer) {
        with { $0.firstBuffer(channels: Int(buffer.format.channelCount), rate: buffer.format.sampleRate) }
    }
    package func sourceStopped() { with { $0.sourceStopped() } }

    private func with(_ body: (MicOpenTimer) -> Void) {
        lock.lock(); let timer = current; lock.unlock()
        if let timer { body(timer) }
    }
}
