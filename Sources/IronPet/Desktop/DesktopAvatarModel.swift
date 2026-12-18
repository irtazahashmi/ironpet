import Foundation
import IronPetCore

/// What the helper's avatar and its card show. The controller writes it, the views read it.
@MainActor
final class DesktopAvatarModel: ObservableObject {
    enum Mode: Equatable { case listening, working, paused, asking, finished, failed }

    @Published var mode: Mode = .listening
    /// A short label of the controller's state ("Got it…", "Working…"). It is never drawn. The controller reads it to tell states apart.
    @Published var title = ""
    @Published var detail = ""
    /// The microphone is open for a follow-up.
    @Published var micOpen = false
    /// A live microphone session listens, so the ring follows the voice.
    @Published var micLive = false
    /// What the pet and the avatar show. Derived from the mode by the controller.
    @Published var presence: DesktopPresence = .idle
    /// The smoothed microphone level, 0 to 1, while the microphone is open.
    @Published var level: Double = 0
    /// How far a question or a rule's countdown has run down, 0 to 1. The countdown runs in logic only; nothing draws it.
    @Published var countdown: Double?
    /// The agent's model thinks and no tool runs.
    @Published var thinking = false
    /// A `wait` runs: the avatar listens instead of thinking or acting.
    @Published var waiting = false
    /// How the last request ended, while its look shows.
    @Published var result: DesktopAvatarLook.Result?
    /// The card next to the avatar: a question or a failure.
    @Published var card: DesktopCard?
    /// Desktop mode is on.
    @Published var modeOn = false
    @Published var companion = Config.DesktopCompanion.flame
    /// A failed request can be run again: it starts from the screen as it is now, and every risky step asks again.
    @Published var canRetry = false
    /// The failed request can go on from where it stopped.
    @Published var canResume = false

    /// Whether the avatar is out of the pet, and how it got there: popped out with the arc, or faded in.
    enum Presentation: Equatable { case hidden, popped, faded }
    @Published var presentation: Presentation = .hidden
    /// The pet's center and the point above its head, in the avatar window's coordinates (origin top left). The avatar pops out of the
    /// first. The second is kept for the pop-out arc.
    @Published var petCenter = CGPoint(x: 100, y: 100)
    @Published var petHead = CGPoint(x: 100, y: 40)
    /// The side of the pet the helper rests on. The x sits on its outer top corner.
    @Published var side: DesktopHelperSide = .right

    /// The pointer rests on the avatar, so its x shows and the avatar holds its resting pose.
    @Published var closeHovered = false

    var look: DesktopAvatarLook {
        DesktopAvatarLook.look(presence: presence, agentThinking: thinking, result: result, modeOn: modeOn, micOpen: micOpen || micLive, level: level, waiting: waiting)
    }

    /// The x on the avatar: stops what runs and hides the helper.
    var onClose: () -> Void = {}
    var onYes: () -> Void = {}
    var onNo: () -> Void = {}
    var onSettings: () -> Void = {}
    /// The x on a card: the card is hidden already. The controller drops it from the model and changes nothing else.
    var onCloseCard: () -> Void = {}
}
