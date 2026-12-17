import Foundation

/// Tells a sound that was heard what it is. The Mac adapter wraps Apple's SoundAnalysis. A fake stands in for tests.
package protocol DesktopSoundClassifying: Sendable {
    /// The confidence from 0 to 1 for each class in `DesktopSoundTriggers.classes`, for `samples` as one short window of audio.
    func classify(_ samples: [Float], sampleRate: Double) async -> [String: Double]
}

/// When ironpet last played a system sound (Pop, Tink), so the microphone does not take it for a snap. Any thread may record it. `lock` guards `last`, the only state.
package final class DesktopOwnSound: @unchecked Sendable {
    package static let shared = DesktopOwnSound()
    /// How long after a sound starts the microphone may still hear it.
    package static let window: TimeInterval = 1

    private let lock = NSLock()
    private var last: Date?

    package init() {}

    package func played(at now: Date = Date()) {
        lock.lock()
        last = now
        lock.unlock()
    }

    package func isRecent(at now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let last else { return false }
        let age = now.timeIntervalSince(last)
        return age >= 0 && age < Self.window
    }
}

/// Snap, double snap and clap as triggers. The microphone's samples go in. A peak that passes `DesktopSoundGate` is classified, and the
/// result is turned into events for `DesktopAgent.startTrigger`. Nothing here stores, sends or logs audio.
@MainActor
package final class DesktopSoundTriggers {
    nonisolated package static let snapClass = "finger_snapping"
    nonisolated package static let clapClass = "clapping"
    nonisolated package static let classes = [snapClass, clapClass]
    /// The lowest confidence that counts. The bench in `LiveSoundClassifierTests` picks it: the lowest of 0.5 to 0.95 with no false
    /// trigger on the bench files, and never below 0.8.
    package static let confidence = 0.8
    /// Two snaps this far apart (seconds) are a double snap.
    package static let doubleRange: ClosedRange<TimeInterval> = 0.15...0.7
    /// A single snap waits this long after the longest gap, for a second snap's peak and its window.
    private static let settle: TimeInterval = 0.1

    private var gate = DesktopSoundGate()
    private let classifier: DesktopSoundClassifying
    private var inFlight = 0
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var nextTask = 0
    /// A snap that waits to see whether a second one follows. Set only when a double snap rule exists.
    private var pendingSnap: Date?

    /// Whether the microphone's samples are looked at: desktop mode is on and an enabled sound rule exists.
    package var isActive: () -> Bool = { false }
    /// Whether an enabled rule has this trigger.
    package var hasRule: (DesktopTrigger) -> Bool = { _ in false }
    package var echo: DesktopEchoGuard = .shared
    package var ownSound: DesktopOwnSound = .shared
    /// Called with an event that may fire a rule.
    package var emit: (DesktopTriggerEvent) -> Void = { _ in }
    /// One line per decision, without audio.
    package var log: (String) -> Void = { _ in }
    package var now: () -> Date = { Date() }

    package init(classifier: DesktopSoundClassifying) {
        self.classifier = classifier
    }

    /// Samples held now, at most 1.5 s.
    package var bufferedCount: Int { gate.bufferedCount }

    /// Empties the buffer and forgets a snap that waits for a second one. Called when desktop mode turns off.
    package func reset() {
        gate.reset()
        pendingSnap = nil
    }

    /// The next chunk of the open microphone. While nothing listens for sounds the chunk is dropped and the buffer emptied, so no sample
    /// reaches the gate or the classifier.
    package func feed(_ samples: [Float]) {
        guard isActive() else {
            if !gate.isEmpty || pendingSnap != nil { reset() }
            return
        }
        let at = now()
        for hit in gate.feed(samples, now: at) { heard(hit) }
        flush(at: at)
    }

    /// A peak was found. It is classified in the background unless the pet itself is making sound.
    private func heard(_ hit: DesktopSoundGate.Hit) {
        if echo.isActive(at: hit.at) || ownSound.isRecent(at: hit.at) {
            log("Sound trigger ignored: ironpet's own voice or sound was playing.")
            return
        }
        inFlight += 1
        let classifier = classifier
        let samples = hit.window
        let id = nextTask
        nextTask += 1
        tasks[id] = Task { [weak self] in
            let scores = await classifier.classify(samples, sampleRate: Double(DesktopSoundGate.sampleRate))
            self?.classified(scores, at: hit.at)
            self?.tasks[id] = nil
        }
    }

    /// Waits for every classification that runs. Tests use it, since the classifier runs off the main actor.
    package func settle() async {
        while let (id, task) = tasks.first {
            await task.value
            tasks[id] = nil
        }
    }

    private func classified(_ scores: [String: Double], at: Date) {
        inFlight -= 1
        let snap = scores[Self.snapClass] ?? 0
        let clap = scores[Self.clapClass] ?? 0
        if snap >= Self.confidence, snap >= clap {
            log("Heard a snap.")
            snapped(at: at)
        } else if clap >= Self.confidence {
            log("Heard a clap.")
            if hasRule(.clap) { emit(DesktopTriggerEvent(.clap, at: at)) }
        }
    }

    /// One classified snap. With a double snap rule it waits for a second one for up to 0.7 s. Without one it fires at once.
    private func snapped(at: Date) {
        let double = hasRule(.doubleSnap)
        let single = hasRule(.snap)
        if let first = pendingSnap {
            let gap = at.timeIntervalSince(first)
            // The same snap seen twice.
            if gap < Self.doubleRange.lowerBound { return }
            pendingSnap = nil
            if double, gap <= Self.doubleRange.upperBound {
                emit(DesktopTriggerEvent(.doubleSnap, at: at))
                return
            }
            if single { emit(DesktopTriggerEvent(.snap, at: first)) }
        }
        if double {
            pendingSnap = at
        } else if single {
            emit(DesktopTriggerEvent(.snap, at: at))
        }
    }

    /// A snap that waited for a second one fires as a single snap once 0.7 s have passed with nothing more on the way.
    package func flush(at now: Date) {
        guard let first = pendingSnap, now.timeIntervalSince(first) >= Self.doubleRange.upperBound + Self.settle,
              inFlight == 0, !gate.hasPending else { return }
        pendingSnap = nil
        if hasRule(.snap) { emit(DesktopTriggerEvent(.snap, at: first)) }
    }
}
