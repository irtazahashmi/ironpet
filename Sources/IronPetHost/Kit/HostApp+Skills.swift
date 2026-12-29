import Foundation
import IronPetCore
import IronPetKit

extension HostApp {
    /// With `skills.autoUpdate` on, installs and updates the skills for the agents found on this computer, once at launch, and says so
    /// in one bubble, as the Mac app does 15 s after it starts. With the switch off it does nothing.
    func startSkillsPass() {
        guard skillsPass == nil else { return }
        skillsPass = Task { @MainActor [weak self] in
            guard let self, self.api.settings.config.skills.autoUpdate else { return }
            let result = RemoteSkills(api: self.api, manager: self.server.skills).autoInstall()
            self.showSkillsBubble(result)
        }
    }

    private func showSkillsBubble(_ result: RemoteSkills.AutoResult) {
        let notice: AutomationNotice
        if let failure = result.failure {
            notice = AutomationNotice(id: "skill-install", symbol: SharedSymbols.warning, tint: .bad,
                                      title: "Could not install the skills", body: failure, expires: 20)
        } else if !result.problems.isEmpty {
            notice = AutomationNotice(id: "skill-install", symbol: SharedSymbols.warning, tint: .warn, title: "Skills installed with problems",
                                      body: SkillInstaller.describe(result.problems.map(\.outcome)), expires: 15)
        } else if !result.installed.isEmpty {
            let body = result.agents.isEmpty ? "Installed in ~/.agents/skills." : "Installed for " + result.agents.joined(separator: ", ") + "."
            notice = AutomationNotice(id: "skill-install", symbol: "checkmark.seal.fill", tint: .good, title: "Skills installed", body: body, expires: 15)
        } else {
            return
        }
        let store = bubbles
        store.show(BubbleBuilders.automationBubble(notice, dismiss: { store.dismiss(notice.id) }, open: nil))
    }
}
