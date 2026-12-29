import Foundation
import IronPetKit

/// Reads a call app's window about once a second while a meeting records, and reports who the app showed as speaking.
/// The reads run on a background queue, because an Accessibility call into a busy app can wait for its timeout.
/// Only the name and the time leave this class. The roster is dropped after each read.
// @unchecked Sendable: `timer` and `reading` are touched only from `start` and `stop`, which the controller calls on the main actor,
// and from the serial `queue` handler, which reads `reading` alone and asks its own timer whether it is cancelled. The reader is used only from that queue.
package final class CallRosterSampler: @unchecked Sendable {
    private let reader: CallRosterReading
    private let frameReader: ZoomSpeakerFrameReader?
    private let gate: SpeakerFrameGate
    private let queue = DispatchQueue(label: "ironpet.call-roster", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var reading = false

    /// `frameReader` is the gallery view's green speaker frame check. The gate keeps it from capturing without Screen Recording.
    package init(reader: CallRosterReading, frameReader: ZoomSpeakerFrameReader? = nil,
         permission: ScreenRecordingPermission = SystemScreenRecordingPermission()) {
        self.reader = reader
        self.frameReader = frameReader
        gate = SpeakerFrameGate(permission: permission)
    }

    /// `onSample` is called on the main queue with the time of the read and the speaker, or nil.
    package func start(onSample: @escaping @MainActor (Date, String?) -> Void) {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, let timer, !reading else { return }
            reading = true
            let at = Date()
            let roster = reader.read()
            // The timer runs only while the meeting records, so a capture happens only then and at most once a second.
            var framed: String?
            if let roster, gate.shouldCapture(recording: !timer.isCancelled, roster: roster) { framed = frameReader?.framedTile(in: roster) }
            let speaker = roster?.activeSpeaker(framed: framed)
            reading = false
            // assumeIsolated is safe here: the block runs on the main queue, which is the main actor's executor.
            DispatchQueue.main.async { MainActor.assumeIsolated { onSample(at, speaker) } }
        }
        self.timer = timer
        timer.resume()
    }

    package func stop() {
        timer?.cancel()
        timer = nil
    }
}
