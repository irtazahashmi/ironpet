import Foundation
import IronPetKit

/// What the microphone reports while a spoken message is recorded.
package enum ConversationMicEvent: Equatable {
    case speechStarted
    /// The first part of the utterance in progress, as a 16 kHz mono WAV, cut at a quiet moment while the user keeps talking.
    /// The `utterance` that ends it carries the rest.
    case piece(Data)
    /// One utterance as a 16 kHz mono WAV, or what is left of it after the pieces.
    case utterance(Data)
    /// Something too short to be speech ended.
    case discarded
    case failed(String)
}

/// What `SpokenMessageRecorder` needs from the microphone. `ConversationMic` is the Mac one; tests send events by hand.
@MainActor
package protocol ConversationListening: AnyObject {
    var onEvent: ((ConversationMicEvent) -> Void)? { get set }
    var levels: LevelBuffer { get }
    /// True while the pet's voice plays. The microphone then needs a louder, longer sound to report `speechStarted`, so the
    /// pet does not interrupt itself.
    var playback: Bool { get set }
    /// Throws `CapabilityError.unsupported` where nothing can listen.
    func start() async throws
    func stop()
    /// Ends the utterance in progress now, as if the user had stopped talking. Reports it as `utterance`, or as `discarded`
    /// when nothing was said.
    func cutNow()
}

/// A microphone that can hand its samples to a second listener while it stays open, so a voice note can use the wake phrase's
/// microphone instead of opening another one.
@MainActor
package protocol SampleObservable: AnyObject {
    /// Sets or clears the one observer. It gets each chunk of 16 kHz mono samples and its level (0...1) on the microphone's own
    /// thread, and must not block.
    func observeSamples(_ observer: (@Sendable ([Int16], Float) -> Void)?)
}

/// Hears nothing.
@MainActor
package final class UnsupportedConversationMic: ConversationListening {
    package var platform = PlatformName.current
    package var onEvent: ((ConversationMicEvent) -> Void)?
    package let levels = LevelBuffer()
    package var playback = false

    package init() {}

    package func start() async throws { throw CapabilityError.unsupported(capability: "ConversationListening", platform: platform) }
    package func stop() {}
    package func cutNow() {}
}
