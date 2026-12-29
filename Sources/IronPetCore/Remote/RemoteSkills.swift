import Foundation

/// The Skills routes (`/v1/settings/skills`), as calls on a `SkillManager`. The desktop app's Settings → General → Skills group works
/// through them, so the skills of a server on another computer are managed on that computer. The rules are the Swift Mac app's
/// (`SkillsSettings`): the same states, the same text, the same problems.
@MainActor
package struct RemoteSkills {
    package init(api: IronPetAPI, manager: SkillManager, copy: Bool = RemoteSkills.copyMode) {
        self.api = api
        self.manager = manager
        self.copy = copy
    }

    package let api: IronPetAPI
    package let manager: SkillManager
    /// Writes a copy per agent instead of a link. A Windows server does, because a link needs Developer Mode there.
    package let copy: Bool

    package nonisolated static var copyMode: Bool {
        #if os(Windows)
        return true
        #else
        return false
        #endif
    }

    /// The home folder the skills go to: `IRONPET_SKILLS_HOME`, else `<root>/skills-home` for a server with its own data folder
    /// (`IRONPET_ROOT`, so a test or trial run never writes into the user's agent folders), else the user's home.
    package nonisolated static func home(environment: [String: String] = ProcessInfo.processInfo.environment,
                                         isolated: Bool = Paths.isIsolated, root: URL = Paths.root) -> URL {
        if let path = environment["IRONPET_SKILLS_HOME"], !path.isEmpty { return URL(fileURLWithPath: path) }
        if isolated { return root.appendingPathComponent("skills-home", isDirectory: true) }
        return SkillInstaller.standardHome
    }

    /// What a launch pass or the switch did.
    package struct AutoResult {
        /// The skills it installed or updated.
        package var installed: [String] = []
        /// The agents that got a link or a copy.
        package var agents: [String] = []
        package var problems: [(skill: String, outcome: SkillInstaller.Outcome)] = []
        /// Set when the install itself threw.
        package var failure: String?
    }

    // MARK: Reads

    /// `installed_for` is what the Mac's row says after "Installed for ".
    package func entry(_ entry: SkillManager.Entry) -> [String: Any] {
        let status = entry.status
        let state = !status.isInstalledAnywhere ? "not_installed" : status.hasOutdated ? "outdated" : "installed"
        let names = status.linkedNames + (status.canonical == .current ? ["Codex and others"] : [])
        return ["name": entry.skill.name, "summary": entry.skill.summary, "state": state, "installed_for": names]
    }

    package func list() -> [String: Any] {
        ["skills": manager.entries().map(entry), "auto_update": api.settings.config.skills.autoUpdate]
    }

    private func unknown(_ name: String) -> RemoteFailure {
        RemoteFailure(status: 404, code: "not_found", message: "no skill named \(name)")
    }

    private func answer(_ name: String, problems: [String]) throws -> [String: Any] {
        guard let current = manager.entries().first(where: { $0.skill.name == name }) else { throw unknown(name) }
        return ["skill": entry(current), "problems": problems]
    }

    // MARK: Actions

    static func problem(_ outcome: SkillInstaller.Outcome) -> String { "\(outcome.agent.name): \(outcome.note ?? outcome.result)" }

    private static func isProblem(_ outcome: SkillInstaller.Outcome) -> Bool { outcome.result == "failed" || outcome.result == "skipped" }

    /// Installs or updates one skill for every agent found on this computer. A failure comes back as a problem line, with status 200.
    package func install(_ name: String) throws -> [String: Any] {
        guard manager.skills.contains(where: { $0.name == name }) else { throw unknown(name) }
        do {
            let results = try manager.install(names: [name], copy: copy)
            return try answer(name, problems: results.flatMap(\.outcomes).filter(Self.isProblem).map(Self.problem))
        } catch {
            return try answer(name, problems: [error.localizedDescription])
        }
    }

    /// Removes the links and copies ironpet wrote and the real copy. A folder that is somebody else's stays.
    package func remove(_ name: String) throws -> [String: Any] {
        guard manager.skills.contains(where: { $0.name == name }) else { throw unknown(name) }
        manager.remove(names: [name])
        return try answer(name, problems: [])
    }

    /// Updates what is installed, then installs what is missing for the agents found here. The Mac's launch pass and switch do the
    /// same. `dismissed` is empty on purpose: the "Not now" of the Mac app is kept in that app's own defaults.
    package func autoInstall() -> AutoResult {
        var result = AutoResult()
        result.installed = manager.updateInstalled()
        let pending = SkillPrompt.pending(manager.entries(), dismissed: [])
        guard !pending.isEmpty else { return result }
        do {
            let results = try manager.install(names: pending.map(\.skill.name), copy: copy)
            for item in results {
                result.installed.append(item.skill.name)
                for outcome in item.outcomes {
                    if Self.isProblem(outcome) { result.problems.append((item.skill.name, outcome)) }
                    else if outcome.result == "linked" || outcome.result == "copied" { result.agents.append(outcome.agent.name) }
                }
            }
            result.agents = Array(Set(result.agents)).sorted()
        } catch {
            result.failure = error.localizedDescription
        }
        return result
    }

    /// `PUT /v1/settings/skills/auto-update`. Turning it on installs the missing skills at once, as the Mac's switch does.
    package func setAutoUpdate(_ on: Bool) -> [String: Any] {
        api.settings.update { $0.skills.autoUpdate = on }
        var problems: [String: [String]] = [:]
        if on {
            let result = autoInstall()
            for item in result.problems { problems[item.skill, default: []].append(Self.problem(item.outcome)) }
            if let failure = result.failure { for skill in manager.skills { problems[skill.name, default: []].append(failure) } }
        }
        var reply = list()
        reply["problems"] = problems
        return reply
    }
}
