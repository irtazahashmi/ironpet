import Darwin
import Foundation
import IronPetKit
import os

/// Logs how much graphics memory (`IOAccelerator (graphics)` in `footprint`) this process holds before and after a speech, diarization,
/// OCR, capture or meeting-processing run, so a leak of GPU memory shows which action grew it (issue 1350). The log has numbers and
/// action names only: no transcript text, no meeting title, no window or app name. Read it with
/// `log show --predicate 'subsystem == "ironpet" AND category == "graphics"' --last 1h`.
package enum GraphicsFootprint {
    /// A run that grows the footprint by more than this also logs the actions that were running at the same time.
    package static let growthThreshold: Int64 = 500 * 1_048_576
    /// A run that changes the footprint by less than this logs at debug level, which the system does not keep. A wake-word chunk
    /// runs about once a second.
    package static let quietDelta: Int64 = 1_048_576

    private static let logger = Logger(subsystem: "ironpet", category: "graphics")
    private static let lock = NSLock()
    // `lock` guards `active`; every read and write below takes it.
    nonisolated(unsafe) private static var active: [String: Int] = [:]

    /// The graphics footprint in bytes, or nil when the system does not report it.
    package static func current() -> Int64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        // Revision 6 added the graphics field. An older kernel returns a shorter struct.
        guard result == KERN_SUCCESS, count >= mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size) else { return nil }
        return info.ledger_tag_graphics_footprint
    }

    /// Runs `body` and logs the footprint before and after it, under the name `action`. The footprint is process-wide, so a delta can
    /// include memory that another action allocated at the same time. The growth line names the actions still running.
    package static func track<T>(_ action: String, _ body: () async throws -> T) async rethrows -> T {
        let before = begin(action)
        defer { end(action, before: before) }
        return try await body()
    }

    /// `track` for a call that blocks its thread.
    package static func trackSync<T>(_ action: String, _ body: () throws -> T) rethrows -> T {
        let before = begin(action)
        defer { end(action, before: before) }
        return try body()
    }

    /// Logs the footprint at a point in time, for work that has no single call to wrap.
    package static func mark(_ point: String) {
        guard let now = current() else { return }
        logger.notice("\(point, privacy: .public) graphics \(now / 1_048_576, privacy: .public) MB")
    }

    /// Starts a run named `action` and returns the call that ends it. For code in `IronPetCore`, which cannot import this file.
    package static func start(_ action: String) -> @Sendable () -> Void {
        let before = begin(action)
        return { end(action, before: before) }
    }

    private static func begin(_ action: String) -> Int64? {
        lock.lock(); active[action, default: 0] += 1; lock.unlock()
        return current()
    }

    private static func end(_ action: String, before: Int64?) {
        let after = current()
        let others: [String] = {
            lock.lock(); defer { lock.unlock() }
            let remaining = (active[action] ?? 1) - 1
            if remaining <= 0 { active[action] = nil } else { active[action] = remaining }
            return active.keys.sorted()
        }()
        guard let before, let after else { return }
        let text = line(action: action, before: before, after: after, active: others)
        if after - before >= growthThreshold {
            logger.error("\(text, privacy: .public)")
        } else if abs(after - before) >= quietDelta {
            logger.notice("\(text, privacy: .public)")
        } else {
            logger.debug("\(text, privacy: .public)")
        }
    }

    /// `speech.transcribe graphics 12 MB -> 640 MB (+628 MB) grew more than 500 MB, also running: capture.display, meeting.diarize`.
    package static func line(action: String, before: Int64, after: Int64, active: [String]) -> String {
        let megabytes = { (bytes: Int64) in bytes / 1_048_576 }
        let delta = after - before
        var text = "\(action) graphics \(megabytes(before)) MB -> \(megabytes(after)) MB (\(delta >= 0 ? "+" : "-")\(megabytes(abs(delta))) MB)"
        if delta >= growthThreshold {
            text += " grew more than \(megabytes(growthThreshold)) MB, also running: \(active.isEmpty ? "nothing else" : active.joined(separator: ", "))"
        }
        return text
    }
}

/// A diarizer that logs the graphics footprint around each `diarize`, for a recording and for the pass over an imported file.
package struct TrackedDiarizer: SpeakerDiarizing {
    package let inner: SpeakerDiarizing

    package init(_ inner: SpeakerDiarizing) { self.inner = inner }

    package func diarize(wav: URL) async throws -> ChunkDiarization {
        try await GraphicsFootprint.track("meeting.diarize") { try await inner.diarize(wav: wav) }
    }
}
