import Foundation

/// Voice mode and desktop mode never both hold the microphone: whichever starts second ends the first. Each side gives the arbiter a way
/// to end itself, and nothing here touches an audio device, so a test drives it with fakes.
@MainActor
package final class MicArbiter {
    package enum Owner: Equatable { case voice, desktop }

    package private(set) var owner: Owner?
    private let end: (Owner) -> Void

    /// `end` stops the given owner: it closes that owner's microphone and its own state.
    package init(end: @escaping (Owner) -> Void) { self.end = end }

    /// `who` is about to open the microphone. The other owner, when it holds it, ends first. Taking it again is a no-op.
    package func acquire(_ who: Owner) {
        if let current = owner, current != who { end(current) }
        owner = who
    }

    /// `who` closed the microphone. Does nothing when the other owner holds it by now.
    package func release(_ who: Owner) {
        if owner == who { owner = nil }
    }
}
