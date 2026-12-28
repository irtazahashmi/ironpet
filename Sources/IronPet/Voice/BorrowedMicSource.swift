import Foundation
import IronPetCore
import IronPetKit
import IronPetMacServer

/// A voice note or dictation that takes its samples from the wake phrase's open microphone instead of opening a second one.
/// Opening a second microphone on a Bluetooth headset makes macOS wait for seconds. The wake microphone already delivers 16 kHz
/// mono samples, so `start` returns at once and the first samples arrive within a buffer. `finish` and `cancel` give the
/// microphone back, and the listener handles its events again.
final class BorrowedMicSource: AudioSource, MicrophoneTimed, @unchecked Sendable {
    var onFailure: (@Sendable (String) -> Void)?
    var onSamples: (@Sendable ([Int16]) -> Void)?
    var logKind = "voice note"

    private let loan: MicLoan
    private let now: () -> TimeInterval
    private let log: (String) -> Void
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var level: (@Sendable (Float) -> Void)?
    private var began: TimeInterval?
    private var logged = false

    init(loan: MicLoan, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         log: @escaping (String) -> Void = MicLog.logOpen) {
        self.loan = loan
        self.now = now
        self.log = log
    }

    func start(level: @escaping @Sendable (Float) -> Void) throws {
        lock.lock()
        began = now()
        self.level = level
        lock.unlock()
        loan.attach(samples: { [weak self] chunk, loudness in self?.receive(chunk, loudness) },
                    failure: { [weak self] message in self?.onFailure?(message) })
    }

    private func receive(_ chunk: [Int16], _ loudness: Float) {
        lock.lock()
        samples += chunk
        let level = level
        let line = firstSamplesLine()
        lock.unlock()
        if let line { log(line) }
        level?(loudness)
        onSamples?(chunk)
    }

    /// The log line for the first samples, once. Call with the lock held.
    private func firstSamplesLine() -> String? {
        guard !logged, let began else { return nil }
        logged = true
        return MicLog.borrowedMessage(kind: logKind, firstSamplesMs: Int(((now() - began) * 1000).rounded()))
    }

    func finish() -> Data {
        loan.giveBack()
        return end(WAV.encode(snapshot()))
    }

    func cancel() {
        loan.giveBack()
        _ = end(Data())
    }

    private func snapshot() -> [Int16] {
        lock.lock(); defer { lock.unlock() }
        return samples
    }

    /// Logs `first samples none` when the loan ended before any arrived.
    private func end(_ result: Data) -> Data {
        lock.lock()
        let line = logged || began == nil ? nil : MicLog.borrowedMessage(kind: logKind, firstSamplesMs: nil)
        logged = true
        lock.unlock()
        if let line { log(line) }
        return result
    }
}
