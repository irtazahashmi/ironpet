import Foundation
import IronPetCore
import IronPetServer

/// The live status of coding agents on a host. The hook script posts each agent event to the agent listener, which folds it into the
/// sessions the pet and the Agents list show. This class keeps the agents' hook files installed as the Mac app does, drops sessions
/// whose agent went quiet, and lets the Agents list focus a session's terminal where the host can open one.
/// The hook is the bash script on a Mac and Linux and `ironpet-hook.exe` on Windows. A Windows host installs hooks only when that
/// program sits beside `IronPetHost.exe`; a host started without it logs that once and installs none.
@MainActor
package final class HostHooks {
    private var installer: HookInstaller?
    private var applied: [HookInstaller.Agent] = []
    private var applyingTracking = true
    private var token: ChangeToken?
    private var petTokens: [ChangeToken] = []
    private var sweeper: Task<Void, Never>?

    package init() {}

    /// What the listener does with one hook event.
    func ingest(_ event: HookEvent, api: IronPetAPI) {
        api.agents.ingest(event, trackAgents: api.settings.config.integrations.trackAgents)
    }

    /// The body of `GET /status`: the sessions, as the Mac app's debug endpoint lists them.
    func status(api: IronPetAPI) -> Data {
        let sessions = api.agents.sessions.map { s in
            ["id": s.id, "source": s.source.rawValue, "status": s.status.label, "workspace": s.workspaceName,
             "prompt": s.prompt ?? "", "detail": s.detail ?? "", "iterm": s.origin.itermSessionID ?? "", "summary": s.summary ?? ""]
        }
        return (try? JSONSerialization.data(withJSONObject: ["sessions": sessions], options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    /// Installs the hooks the config chooses and keeps them in step with later changes, drops quiet sessions every minute, and sets up
    /// focusing a session's window. Called once the agent listener runs, so a hook that fires at once finds the port.
    func start(api: IronPetAPI, settings: HostSettings) {
        if let appInfo = HostWindows.appInfo { api.agents.attach(appInfo: appInfo) }
        api.agents.focusHandler = HostWindows.focusHandler(api: api)
        api.agents.isAppInstalled = HostWindows.isAppInstalled
        // The pet's mood and badge follow the sessions, so the desktop app's pet shows a running agent and a question.
        petTokens = api.pet.follow(agents: api.agents, alerts: api.alerts)
        // A copy of the host with its own IRONPET_ROOT must not rewrite the user's real agent configs.
        if var locations = settings.hookLocations ?? (Paths.isIsolated ? nil : HookInstaller.Locations()), Self.hasProgram(&locations) {
            installer = HookInstaller(locations: locations)
            applyingTracking = api.settings.config.integrations.trackAgents
            applied = api.settings.config.integrations.activeAgents
            install(applied, quietly: true)
            token = ConfigStore.shared.changes.observe { [weak self, weak api] in
                DispatchQueue.main.async { MainActor.assumeIsolated { if let api { self?.configChanged(api.settings.config) } } }
            }
        }
        sweeper?.cancel()
        sweeper = Task { [weak api] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                api?.agents.sweep()
            }
        }
    }

    /// On Windows the installer copies `ironpet-hook.exe` from beside the host, so it needs that file. Returns false, after one log line,
    /// when there is none. Elsewhere the script is part of the installer and this is always true.
    private static func hasProgram(_ locations: inout HookInstaller.Locations) -> Bool {
        guard locations.windows else { return true }
        if locations.hookSource == nil { locations.hookSource = HookInstaller.bundledProgram() }
        if locations.hookSource != nil { return true }
        if !loggedMissingProgram {
            loggedMissingProgram = true
            NSLog("ironpet: \(HookInstaller.programName) is not beside the host, so no agent hooks are installed")
        }
        return false
    }

    private static var loggedMissingProgram = false

    func stop() {
        sweeper?.cancel()
        sweeper = nil
        token = nil
        petTokens = []
    }

    /// The Mac app's rule: hooks of an agent that the config newly watches go in, those it stops watching come out, and turning tracking
    /// off leaves nothing of ironpet in any agent's config.
    private func configChanged(_ config: Config) {
        guard let installer else { return }
        let wanted = config.integrations.activeAgents
        install(wanted.filter { !applied.contains($0) }, quietly: false)
        do { try installer.uninstall(applied.filter { !wanted.contains($0) }) } catch { NSLog("ironpet: could not remove agent hooks: \(error)") }
        if applyingTracking, !config.integrations.trackAgents {
            do { try installer.uninstall(HookInstaller.Agent.allCases.filter { installer.isInstalled($0) }) } catch {
                NSLog("ironpet: could not remove agent hooks: \(error)")
            }
        }
        applied = wanted
        applyingTracking = config.integrations.trackAgents
    }

    private func install(_ agents: [HookInstaller.Agent], quietly: Bool) {
        do { try installer?.install(agents) } catch { NSLog("ironpet: could not \(quietly ? "refresh" : "install") agent hooks: \(error)") }
    }
}

extension HostApp {
    /// What the agent listener does with a hook event and with `GET /status`.
    var hookEventHandler: AgentListener.EventHandler? {
        { [weak self] event in
            guard let self else { return }
            hooks.ingest(event, api: api)
        }
    }

    var hookStatusProvider: AgentListener.StatusProvider? {
        { [weak self] in
            guard let self else { return Data() }
            return hooks.status(api: api)
        }
    }
}
