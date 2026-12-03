import Foundation

/// The nine slots of the onboarding window, in order. The slots are fixed so the indicator always reads "n of 9";
/// `OnboardingStep.implemented` lists the ones that have content yet, and the window only walks those.
public enum OnboardingStep: String, CaseIterable, Codable, Sendable {
    case welcome, agent, apps, voice, screen, aboutYou, pet, openAtLogin, ready

    /// Slots that have a screen. A later step adds its case here and its view to `OnboardingWindow`; nothing else changes.
    public static let implemented: [OnboardingStep] = [.welcome, .agent, .apps, .voice, .screen, .aboutYou, .pet, .openAtLogin, .ready]

    /// The steps of the phone's own setup: no screen step, because the phone has no screen to read for the agent. Each other step is the
    /// phone's version of the desktop step of the same name.
    public static let phone: [OnboardingStep] = [.welcome, .agent, .apps, .voice, .aboutYou, .pet, .ready]

    public static var total: Int { allCases.count }

    public var title: String {
        switch self {
        case .welcome: "Welcome"
        case .agent: "Agent"
        case .apps: "Apps"
        case .voice: "Voice"
        case .screen: "Screen"
        case .aboutYou: "About you"
        case .pet: "Pet"
        case .openAtLogin: "Open at login"
        case .ready: "Ready"
        }
    }

    /// Position among all nine slots, starting at 1.
    public var number: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    /// "Voice · 4 of 9".
    public var indicator: String { "\(title) · \(number) of \(Self.total)" }

    /// Welcome, Agent and Ready cannot be skipped: the first two need an answer and the last ends the flow.
    public var canSkip: Bool { ![.welcome, .agent, .ready].contains(self) }

    /// The Settings page that holds this step's choices, used by "Set up in Settings".
    public var settingsPage: String? {
        switch self {
        case .welcome, .ready: nil
        case .agent: "general"
        case .apps: "integrations"
        case .voice: "voice"
        case .screen: "screen"
        case .aboutYou: "memory"
        case .pet: "general"
        case .openAtLogin: "general"
        }
    }
}

/// What survives a quit: where the user is, what each step recorded and which steps they skipped.
public struct OnboardingProgress: Codable, Equatable, Sendable {
    public var step: OnboardingStep = .welcome
    /// One short line per step that was answered, shown on the ready screen. Steps write it when the user confirms.
    public var answers: [OnboardingStep: String] = [:]
    public var skipped: Set<OnboardingStep> = []
    /// Set by "Not now" and by Start. A finished flow never opens again.
    public var finished = false

    public init() {}

    private enum CodingKeys: String, CodingKey { case step, answers, skipped, finished }

    // Keyed by raw value so the file stays readable JSON and an unknown step from a newer build is dropped, not fatal.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        step = (try? c.decode(OnboardingStep.self, forKey: .step)) ?? .welcome
        let raw = (try? c.decode([String: String].self, forKey: .answers)) ?? [:]
        answers = Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in OnboardingStep(rawValue: key).map { ($0, value) } })
        skipped = Set(((try? c.decode([String].self, forKey: .skipped)) ?? []).compactMap(OnboardingStep.init(rawValue:)))
        finished = (try? c.decode(Bool.self, forKey: .finished)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(step, forKey: .step)
        try c.encode(Dictionary(uniqueKeysWithValues: answers.map { ($0.key.rawValue, $0.value) }), forKey: .answers)
        try c.encode(skipped.map(\.rawValue).sorted(), forKey: .skipped)
        try c.encode(finished, forKey: .finished)
    }
}

/// The state machine behind the window: which step shows, Back, Skip and the ready summary.
public struct OnboardingFlow: Equatable, Sendable {
    public struct SummaryRow: Equatable, Sendable {
        public let step: OnboardingStep
        /// Nil when the step was skipped.
        public let detail: String?
        /// The Settings page the "Set up in Settings" link opens; only set for a skipped step.
        public let settingsPage: String?
    }

    public private(set) var progress: OnboardingProgress
    public let steps: [OnboardingStep]

    /// A saved step the build no longer has (or a flow with no steps) starts over at the first step.
    public init(progress: OnboardingProgress = OnboardingProgress(), steps: [OnboardingStep] = OnboardingStep.implemented) {
        self.steps = steps.isEmpty ? [.welcome] : steps
        self.progress = progress
        if !self.steps.contains(progress.step) { self.progress.step = self.steps[0] }
    }

    public var current: OnboardingStep { progress.step }
    private var index: Int { steps.firstIndex(of: current) ?? 0 }
    public var canGoBack: Bool { index > 0 }
    public var isLast: Bool { index == steps.count - 1 }
    public var canSkip: Bool { current.canSkip }

    public mutating func next() {
        guard !isLast else { return }
        progress.step = steps[index + 1]
    }

    /// Returns to the previous step. Its answer stays, so the choice shows as before.
    public mutating func back() {
        guard canGoBack else { return }
        progress.step = steps[index - 1]
    }

    /// Marks the current step skipped and moves on. A no-op on a step that cannot be skipped.
    public mutating func skip() {
        guard canSkip else { return }
        progress.skipped.insert(current)
        progress.answers[current] = nil
        next()
    }

    /// Records the answer for the current step. Answering a step that was skipped earlier un-skips it.
    public mutating func answer(_ text: String) {
        answer(text, for: current)
    }

    /// Records the answer for any step, for a result that arrives after the user has moved on (a pet that finished drawing).
    public mutating func answer(_ text: String, for step: OnboardingStep) {
        progress.answers[step] = text
        progress.skipped.remove(step)
    }

    public func answer(for step: OnboardingStep) -> String? { progress.answers[step] }

    public mutating func finish() { progress.finished = true }

    /// One row per step between Welcome and Ready: its answer, or the link for a step that was skipped or never answered.
    public var summary: [SummaryRow] {
        steps.filter { $0 != .welcome && $0 != .ready }.map { step in
            if let detail = progress.answers[step], !progress.skipped.contains(step) {
                return SummaryRow(step: step, detail: detail, settingsPage: nil)
            }
            return SummaryRow(step: step, detail: nil, settingsPage: step.settingsPage)
        }
    }
}
