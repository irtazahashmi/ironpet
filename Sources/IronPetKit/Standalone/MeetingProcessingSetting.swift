import Foundation

/// The iPhone's choice of where its meetings are processed, and what the settings row shows for it. The choice stays on the phone
/// (the app keeps it in its defaults); a phone set to itself saves a finished meeting, which carries `processed_by`, and a phone set to the Mac saves a waiting one.
public struct MeetingProcessingSetting: Equatable, Sendable {
    public enum Choice: String, Sendable { case thisPhone, jobHost }

    /// What the phone has installed, as the settings row reads it.
    public struct Models: Equatable, Sendable {
        public var speechToText: Bool
        public var diarizer: Bool
        public var speakerEmbedding: Bool
        /// A summary model the phone can run: an API key or an on-device model.
        public var summariser: Bool

        public init(speechToText: Bool, diarizer: Bool, speakerEmbedding: Bool, summariser: Bool) {
            self.speechToText = speechToText; self.diarizer = diarizer; self.speakerEmbedding = speakerEmbedding; self.summariser = summariser
        }

        /// The names of the models that are missing, in the order the setup lists them.
        public var missing: [String] {
            var names: [String] = []
            if !speechToText { names.append("Speech to text") }
            if !diarizer { names.append("Speaker labels") }
            if !speakerEmbedding { names.append("Speaker voices") }
            if !summariser { names.append("a summary model") }
            return names
        }
    }

    public var chosen: Choice
    public var models: Models
    /// The name of the job host as the phone knows it, nil when it knows none.
    public var hostName: String?

    /// Whether the phone knows a Mac to hand meetings to. A phone that knows none cannot hand over, so it processes them itself.
    public var hostKnown: Bool

    public init(chosen: Choice, models: Models, hostName: String?, hostKnown: Bool = true) {
        self.chosen = chosen; self.models = models; self.hostName = hostName; self.hostKnown = hostKnown
    }

    /// Processing on the phone is offered only when every model it needs is installed.
    public var phoneOffered: Bool { models.missing.isEmpty }

    /// Where meetings go now. A phone set to itself whose model went missing falls back to the host, so a meeting never waits for a
    /// model that cannot run. A phone with no Mac paired keeps processing on itself, as it did before this setting existed: its recordings
    /// wait for the models there, not for a host that does not exist.
    public var effective: Choice { !hostKnown || (chosen == .thisPhone && phoneOffered) ? .thisPhone : .jobHost }

    /// The row for "On this iPhone". Says which models are missing when it is not offered.
    public var phoneDetail: String {
        phoneOffered ? "Transcripts and summaries are made on this iPhone." : "Not available. Missing: \(models.missing.joined(separator: ", "))."
    }

    public var hostLabel: String { "On \(hostName ?? "the Mac")" }

    /// What a meeting that another device processes says, naming the device. The Mac may be reachable and busy, or not reachable.
    public static func waitingNotice(hostName: String?, reachable: Bool) -> String {
        let name = hostName ?? "the Mac"
        return reachable ? "\(name) is making the transcript." : "Waiting for \(name) to make the transcript."
    }
}
