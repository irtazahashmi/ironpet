import Foundation

/// What "Build a new pet" sends: the `ironpet-pets` skill, called by name. The skill holds the atlas layout and the steps.
package enum PetPrompt {
    package static let skillName = "ironpet-pets"

    package static func build(description: String) -> String {
        "/\(skillName) \(description.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// The request for a background job: it has no chat to type a slash command into, so the skill is named in words.
    package static func job(description: String) -> String {
        "Use the \(skillName) skill to draw this pet and save its sheet in ~/.ironpet/pets: "
            + description.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether an agent on this Mac has the skill.
    package static var isSkillInstalled: Bool {
        SkillManager.standard.entries().first { $0.skill.name == skillName }?.status.isInstalledAnywhere ?? false
    }

    /// Installs the skill for the agents found on this Mac when none has it, the way Settings → Skills does.
    package static func ensureSkillInstalled() {
        guard !isSkillInstalled else { return }
        do { try SkillManager.standard.install(names: [skillName]) } catch { NSLog("ironpet: could not install the \(skillName) skill: \(error)") }
    }
}
