import Foundation
import IronPetKit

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
