import Foundation

/// One repeating background job: its base interval and whether the power multiplier stretches it.
package struct JobSpec: Equatable, Sendable {
    package let name: String
    package let base: TimeInterval
    package let stretches: Bool

    package init(_ name: String, every base: TimeInterval, stretches: Bool = true) {
        self.name = name
        self.base = base
        self.stretches = stretches
    }
}

/// The intervals of the app's background jobs in one place, so a test reads what each owner asks the helper for.
/// A job the user waits on (a running turn, an open chat, dictation, a voice note, a meeting or call recording) is not stretched.
package enum BackgroundJobs {
    package static let configPoll = JobSpec("config-poll", every: 2)
    package static let automationPoll = JobSpec("automation-poll", every: 2)
    package static let dashboardPoll = JobSpec("dashboard-poll", every: 2)
    package static let meetingProcessing = JobSpec("meeting-processing", every: 60)
    package static let bubbleStoreSweep = JobSpec("bubble-store-sweep", every: 60)
    package static let memoryReflector = JobSpec("memory-reflector", every: 60)
    package static let journal = JobSpec("journal", every: 60)
    package static let inboxScan = JobSpec("inbox-scan", every: 60)
    package static let inboxReview = JobSpec("inbox-review", every: 60)
    package static let welcomeBack = JobSpec("welcome-back", every: 2)
    package static let roomSuggestions = JobSpec("room-suggestions", every: 30)
    package static let bubbleSweep = JobSpec("bubble-sweep", every: 1)
    package static let updateQuietMoment = JobSpec("update-quiet-moment", every: 30)
    /// The microphone read while a process holds the microphone: a call may be starting or recording.
    package static let callActiveRead = JobSpec("call-active-read", every: 2, stretches: false)
    /// The read while nothing holds the microphone, with change listeners installed.
    package static let callSafetyRead = JobSpec("call-safety-read", every: 30)
    /// The read while nothing holds the microphone, when the listeners did not install.
    package static let callPollRead = JobSpec("call-poll-read", every: 2)

    package static let all: [JobSpec] = [
        configPoll, automationPoll, dashboardPoll, meetingProcessing, bubbleStoreSweep, memoryReflector, journal, inboxScan,
        inboxReview, welcomeBack, roomSuggestions, bubbleSweep, updateQuietMoment, callActiveRead, callSafetyRead, callPollRead,
    ]
}

extension RepeatingJob {
    package convenience init(_ spec: JobSpec, power: PowerState? = nil, clock: JobClock? = nil, action: @escaping @MainActor () -> Void) {
        self.init(every: spec.base, stretches: spec.stretches, power: power, clock: clock, action: action)
    }
}
