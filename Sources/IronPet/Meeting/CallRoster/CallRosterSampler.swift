import Foundation
import IronPetKit

/// Reads a call app's window about once a second while a meeting records, and reports who the app showed as speaking.
/// The reads run on a background queue, because an Accessibility call into a busy app can wait for its timeout.
/// Only the name and the time leave this class. The roster is dropped after each read.
// @unchecked Sendable: `timer` and `reading` are touched only from `start` and `stop`, which the controller calls on the main actor,
// and from the serial `queue` handler, which reads `reading` alone. The reader is used only from that queue.
final class CallRosterSampler: @unchecked Sendable {
    private let reader: CallRosterReading
    private let queue = DispatchQueue(label: "ironpet.call-roster", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var reading = false

    init(reader: CallRosterReading) {
        self.reader = reader
    }

    /// `onSample` is called on the main queue with the time of the read and the speaker, or nil.
    func start(onSample: @escaping @MainActor (Date, String?) -> Void) {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self, !reading else { return }
            reading = true
            let at = Date()
            let speaker = reader.read()?.activeSpeaker
            reading = false
            // assumeIsolated is safe here: the block runs on the main queue, which is the main actor's executor.
            DispatchQueue.main.async { MainActor.assumeIsolated { onSample(at, speaker) } }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}
