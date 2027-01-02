import Foundation

/// `GET` and `PUT /v1/settings/sessions`: where the Open button of a coding-agent session goes, whether ironpet tracks coding agents,
/// and which agents it watches. The Mac's Settings, General shows the same three things. The route only writes the config. The hook
/// installer's config observer adds or removes the agents' hooks afterwards, as it does for a change made on the Mac.
@MainActor
package struct RemoteSessionSettings {
    package init(api: IronPetAPI, found: @escaping () -> [HookInstaller.Agent] = { HookInstaller.Agent.allCases.filter(\.isPresent) },
                 canWatch: Bool? = nil) {
        self.api = api
        self.found = found
        #if os(Windows)
        self.canWatch = canWatch ?? (HookInstaller.bundledProgram() != nil)
        #else
        self.canWatch = canWatch ?? true
        #endif
    }

    package let api: IronPetAPI
    /// The agents found on this computer. Tests inject it, so they do not depend on the machine's agents.
    package let found: () -> [HookInstaller.Agent]
    /// Whether this server installs agent hooks. A Windows server does when `ironpet-hook.exe` is beside it.
    package let canWatch: Bool

    package func get() -> [String: Any] {
        let config = api.settings.config
        let canOpen = api.agents.focusHandler != nil && api.agents.isAppInstalled != nil
        var choices: [OpenTarget] = []
        if canOpen, let isInstalled = api.agents.isAppInstalled {
            choices = Editors.available(custom: config.editors, isInstalled: isInstalled)
        }
        let saved = config.openIn
        if saved != Editors.auto, !choices.contains(where: { $0.bundleID == saved }) {
            let name = (Editors.custom(config.editors) + Editors.builtIn).first { $0.bundleID == saved }?.name ?? saved
            choices.append(OpenTarget(name: name, bundleID: saved))
        }
        var agents: [[String: Any]] = []
        if canWatch {
            let present = found()
            let home = Paths.home.path
            for agent in HookInstaller.Agent.allCases where present.contains(agent) || config.integrations.watches(agent) {
                agents.append([
                    "id": agent.rawValue, "name": agent.displayName, "present": present.contains(agent),
                    "watched": config.integrations.watches(agent),
                    "note": agent.watchNote.map { $0 as Any } ?? NSNull(),
                    "config_file": HookInstaller.displayPath(agent.configFile.path, home: home, windows: HookInstaller.Locations.onWindows),
                ])
            }
        }
        return ["open_in": saved, "can_open": canOpen, "open_choices": choices.map { ["id": $0.bundleID, "name": $0.name] },
                "track_agents": config.integrations.trackAgents, "can_watch": canWatch, "agents": agents]
    }

    /// Takes exactly one of `open_in`, `track_agents` and `watch`. Anything else changes nothing and answers 400.
    package func put(_ body: [String: Any]) throws -> [String: Any] {
        let keys = Set(body.keys)
        guard keys.count == 1, let key = keys.first, ["open_in", "track_agents", "watch"].contains(key) else {
            throw RemoteFailure.invalid("send exactly one of open_in, track_agents and watch")
        }
        switch key {
        case "open_in":
            guard let value = body[key] as? String, (1...200).contains(value.count) else {
                throw RemoteFailure.invalid("open_in must be \"auto\" or an app's bundle id of 1 to 200 characters")
            }
            api.settings.update { $0.openIn = value }
        case "track_agents":
            guard let on = body[key] as? Bool else { throw RemoteFailure.invalid("track_agents must be true or false") }
            guard canWatch else { throw RemoteDesktopHost.unavailable("Watching coding agents") }
            let present = found()
            api.settings.update { $0.integrations.setTracking(on, found: present) }
        default:
            guard let watch = body[key] as? [String: Any], Set(watch.keys) == ["id", "on"],
                  let id = watch["id"] as? String, let agent = HookInstaller.Agent(rawValue: id), let on = watch["on"] as? Bool else {
                throw RemoteFailure.invalid("watch must be {\"id\": an agent id, \"on\": true or false}")
            }
            guard canWatch else { throw RemoteDesktopHost.unavailable("Watching coding agents") }
            api.settings.update { $0.integrations.setWatches(on, agent) }
        }
        return get()
    }
}
