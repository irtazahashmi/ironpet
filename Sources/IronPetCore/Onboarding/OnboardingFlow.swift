import Foundation

/// The nine slots of the onboarding window, in order. The slots are fixed so the indicator always reads "n of 9";
/// `OnboardingStep.implemented` lists the ones that have content yet, and the window only walks those.
package enum OnboardingStep: String, CaseIterable, Codable {
    case welcome, agent, apps, voice, screen, aboutYou, pet, openAtLogin, ready

    /// Slots that have a screen. A later step adds its case here and its view to `OnboardingWindow`; nothing else changes.
    package static let implemented: [OnboardingStep] = [.welcome, .agent, .apps, .voice, .screen, .aboutYou, .pet, .openAtLogin, .ready]

    package static var total: Int { allCases.count }

    package var title: String {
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
    package var number: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    /// "Voice · 4 of 9".
    package var indicator: String { "\(title) · \(number) of \(Self.total)" }

    /// Welcome, Agent and Ready cannot be skipped: the first two need an answer and the last ends the flow.
    package var canSkip: Bool { ![.welcome, .agent, .ready].contains(self) }

    /// The Settings page that holds this step's choices, used by "Set up in Settings".
    package var settingsPage: String? {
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
package struct OnboardingProgress: Codable, Equatable {
    package var step: OnboardingStep = .welcome
    /// One short line per step that was answered, shown on the ready screen. Steps write it when the user confirms.
    package var answers: [OnboardingStep: String] = [:]
    package var skipped: Set<OnboardingStep> = []
    /// Set by "Not now" and by Start. A finished flow never opens again.
    package var finished = false

    package init() {}

    private enum CodingKeys: String, CodingKey { case step, answers, skipped, finished }

    // Keyed by raw value so the file stays readable JSON and an unknown step from a newer build is dropped, not fatal.
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        step = (try? c.decode(OnboardingStep.self, forKey: .step)) ?? .welcome
        let raw = (try? c.decode([String: String].self, forKey: .answers)) ?? [:]
        answers = Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in OnboardingStep(rawValue: key).map { ($0, value) } })
        skipped = Set(((try? c.decode([String].self, forKey: .skipped)) ?? []).compactMap(OnboardingStep.init(rawValue:)))
        finished = (try? c.decode(Bool.self, forKey: .finished)) ?? false
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(step, forKey: .step)
        try c.encode(Dictionary(uniqueKeysWithValues: answers.map { ($0.key.rawValue, $0.value) }), forKey: .answers)
        try c.encode(skipped.map(\.rawValue).sorted(), forKey: .skipped)
        try c.encode(finished, forKey: .finished)
    }
}

/// The state machine behind the window: which step shows, Back, Skip and the ready summary.
package struct OnboardingFlow: Equatable {
    package struct SummaryRow: Equatable {
        package let step: OnboardingStep
        /// Nil when the step was skipped.
        package let detail: String?
        /// The Settings page the "Set up in Settings" link opens; only set for a skipped step.
        package let settingsPage: String?
    }

    package private(set) var progress: OnboardingProgress
    package let steps: [OnboardingStep]

    /// A saved step the build no longer has (or a flow with no steps) starts over at the first step.
    package init(progress: OnboardingProgress = OnboardingProgress(), steps: [OnboardingStep] = OnboardingStep.implemented) {
        self.steps = steps.isEmpty ? [.welcome] : steps
        self.progress = progress
        if !self.steps.contains(progress.step) { self.progress.step = self.steps[0] }
    }

    package var current: OnboardingStep { progress.step }
    private var index: Int { steps.firstIndex(of: current) ?? 0 }
    package var canGoBack: Bool { index > 0 }
    package var isLast: Bool { index == steps.count - 1 }
    package var canSkip: Bool { current.canSkip }

    package mutating func next() {
        guard !isLast else { return }
        progress.step = steps[index + 1]
    }

    /// Returns to the previous step. Its answer stays, so the choice shows as before.
    package mutating func back() {
        guard canGoBack else { return }
        progress.step = steps[index - 1]
    }

    /// Marks the current step skipped and moves on. A no-op on a step that cannot be skipped.
    package mutating func skip() {
        guard canSkip else { return }
        progress.skipped.insert(current)
        progress.answers[current] = nil
        next()
    }

    /// Records the answer for the current step. Answering a step that was skipped earlier un-skips it.
    package mutating func answer(_ text: String) {
        answer(text, for: current)
    }

    /// Records the answer for any step, for a result that arrives after the user has moved on (a pet that finished drawing).
    package mutating func answer(_ text: String, for step: OnboardingStep) {
        progress.answers[step] = text
        progress.skipped.remove(step)
    }

    package func answer(for step: OnboardingStep) -> String? { progress.answers[step] }

    package mutating func finish() { progress.finished = true }

    /// One row per step between Welcome and Ready: its answer, or the link for a step that was skipped or never answered.
    package var summary: [SummaryRow] {
        steps.filter { $0 != .welcome && $0 != .ready }.map { step in
            if let detail = progress.answers[step], !progress.skipped.contains(step) {
                return SummaryRow(step: step, detail: detail, settingsPage: nil)
            }
            return SummaryRow(step: step, detail: nil, settingsPage: step.settingsPage)
        }
    }
}

/// Saves `OnboardingProgress` as `~/.ironpet/onboarding.json`.
package struct OnboardingStore {
    package let file: URL

    package init(file: URL = Paths.root.appendingPathComponent("onboarding.json")) {
        self.file = file
    }

    package func load() -> OnboardingProgress? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(OnboardingProgress.self, from: data)
    }

    package func save(_ progress: OnboardingProgress) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(progress).write(to: file, options: .atomic)
        } catch {
            NSLog("ironpet: could not save onboarding progress: \(error)")
        }
    }

    /// Whether the window should open. Saved progress decides first, so a user who quit halfway resumes even after a step
    /// wrote config.json. With no progress, only a Mac where ironpet never ran qualifies: no config.json (one brought from
    /// another Mac counts as set up) and the old welcome window never finished.
    package func isNeeded(configExists: Bool, legacyCompleted: Bool) -> Bool {
        if let progress = load() { return !progress.finished }
        return !configExists && !legacyCompleted
    }
}
