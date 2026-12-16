import ActivityKit
import Foundation
import os

/// How a request to show a Live Activity ended.
enum LiveActivityStart: Equatable {
    case shown
    /// The person turned Live Activities off for IronPet (`areActivitiesEnabled` is false).
    case disabled
    /// iOS refused the request, for example with `ActivityAuthorizationError.visibility` in the background.
    case refused(LiveActivityRefusal)

    var isShown: Bool { self == .shown }
}

/// The error of a refused `Activity.request`, kept as the text the person reads and the identifiers the log needs.
struct LiveActivityRefusal: Equatable {
    var domain: String
    var code: Int
    var reason: String

    init(_ error: Error) {
        let ns = error as NSError
        domain = ns.domain
        code = ns.code
        reason = Self.reason(for: error)
    }

    /// Names the cause the person can act on. The cases of `ActivityAuthorizationError` have the three that matter here.
    static func reason(for error: Error) -> String {
        switch error as? ActivityAuthorizationError {
        case .visibility:
            "it was started while IronPet was in the background, which iOS only allows from an intent that starts a Live Activity."
        case .targetMaximumExceeded:
            "IronPet already shows the most Live Activities iOS allows an app. End one and try again."
        case .globalMaximumExceeded:
            "the phone already shows the most Live Activities iOS allows. End one from another app and try again."
        default:
            error.localizedDescription
        }
    }

    init(domain: String, code: Int, reason: String) {
        self.domain = domain
        self.code = code
        self.reason = reason
    }

    /// The log line of a refusal. The domain and the code tell `ActivityAuthorizationError.visibility` from the other causes.
    var logText: String { "\(domain) \(code): \(reason)" }

    /// How many activities of each kind run, for the log. Shows whether the pet activity played a part in a refusal.
    @MainActor static func runningCounts() -> String {
        "pet \(Activity<PetActivityAttributes>.activities.count), voice \(Activity<VoiceListeningAttributes>.activities.count), recording \(Activity<MeetingRecordingAttributes>.activities.count)"
    }
}

/// Asks the system to show a Live Activity. Tests pass a closure that throws, because ActivityKit does not run in the unit tests.
typealias ActivityRequest<A: ActivityAttributes> = (A, ActivityContent<A.ContentState>) throws -> Activity<A>

enum LiveActivityRequest {
    static func system<A: ActivityAttributes>() -> ActivityRequest<A> {
        { attributes, content in try Activity.request(attributes: attributes, content: content) }
    }

    /// Requests the activity and says how it ended. `enabled` is `ActivityAuthorizationInfo().areActivitiesEnabled` unless a test replaces it.
    @MainActor static func run<A: ActivityAttributes>(
        attributes: A, content: ActivityContent<A.ContentState>, enabled: () -> Bool, request: ActivityRequest<A>, logger: Logger,
        counts: () -> String = LiveActivityRefusal.runningCounts, assign: (Activity<A>) -> Void
    ) -> LiveActivityStart {
        guard enabled() else {
            logger.error("Live Activities are off for IronPet, so the system may stop the recording")
            return .disabled
        }
        do {
            assign(try request(attributes, content))
            return .shown
        } catch {
            let refusal = LiveActivityRefusal(error)
            let running = counts()
            logger.error("iOS refused the Live Activity: \(refusal.logText, privacy: .public). Running: \(running, privacy: .public)")
            return .refused(refusal)
        }
    }
}
