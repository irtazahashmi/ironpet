import Foundation
import IronPetCore
import IronPetKit

/// The voice agent on a Windows or Linux server. The engine is the Mac server's: `DesktopAgent` and `DesktopAgentRunner` carry a request from a
/// recording to the end and publish what the avatar, the card and the marker show. These servers have none of the Mac adapters, so the base
/// screen refuses every call, and every run goes through `makeRemoteScreen`: the tool channel of the desktop app that spoke, which is
/// the one on this computer or one on another. The recording is read by the models of this computer when no voice key is set.
@MainActor
package final class HostDesktopAgent {
    package static func hostExtension() -> HostApp.Extension {
        let agent = HostDesktopAgent()
        return HostApp.Extension(name: "desktop-agent", startup: { host in agent.start(on: host) }, shutdown: { _ in agent.stop() })
    }

    package private(set) var runner: DesktopAgentRunner?
    /// A model that replaces the keys' choice, for a test or a check with a made-up model. Nil reads the settings.
    package var model: (() -> DesktopModelProvider?)?
    private var refusing: RefusingDeviceCalls?
    private var configToken: ChangeToken?

    package init() {}

    /// How many calls reached the base screen, which refuses all of them. Every run goes through a desktop app, so this stays 0.
    package var refusedCalls: Int { refusing?.refused ?? 0 }

    package func start(on host: HostApp) {
        guard runner == nil else { return }
        let config = ConfigStore.shared
        let refusing = RefusingDeviceCalls()
        self.refusing = refusing
        let base = DeviceDesktopScreen(device: refusing)
        let agent = DesktopAgent(screen: base, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.fastPath.removesFillers = { config.config.voice.removeFillerWords }
        agent.triggers = DesktopTriggerRules(file: Paths.root.appendingPathComponent("desktop-triggers.json"))
        agent.locked = { false }
        agent.modeOn = { false }
        agent.makeProvider = { [weak self, weak agent] in
            if let model = self?.model { return model() }
            #if DEBUG
            if let scripted = ScriptedDesktopProvider() { return scripted }
            #endif
            // Anthropic and OpenAI with the server's keys. The Codex CLI needs a launcher this host does not have, so ChatGPT plan is not
            // offered here and the choice reads as a missing key.
            switch DesktopProviders(keys: BuiltinAgent.keys, transport: WholeBodyDesktopTransport(), codex: nil).resolve(config.config.desktopControl) {
            case .ready(let provider): return provider
            case .missing(let problem):
                agent?.missingKey = problem
                return nil
            }
        }
        let runner = DesktopAgentRunner(agent: agent, config: { config.config })
        runner.transcribe = { [secrets = host.secretStore, keys = host.apiKeys] clip, _ in
            let voiceKey = VoiceKey(store: secrets, keys: keys)
            let picked = APIKeys.live.selectedValue(for: .desktopSpeech)
            return try await DesktopHostSpeech.transcribe(clip, config: config.config, voiceKey: voiceKey, pickedKey: picked)
        }
        agent.onState = { [weak runner] state in runner?.stateChanged(state) }
        base.drawSink = { [weak runner] shapes, message, window, app in
            MainActor.assumeIsolated { runner?.drawing(shapes, message: message, window: window, app: app) }
        }
        self.runner = runner
        host.api.attach(desktopAgent: runner)
        host.api.desktopAgent?.actsThroughDevice = true
        // A desktop app, on this computer or another, gets a screen that calls its tools. The drawing, the card and the marker go through
        // the same runner, at the positions the app reported. No meeting quiet: this host has no recorder of its own to ask.
        host.api.desktopAgent?.makeRemoteScreen = { [weak runner] calls in
            let remote = DeviceDesktopScreen(device: calls)
            remote.drawSink = { shapes, message, window, app in runner?.drawing(shapes, message: message, window: window, app: app) }
            remote.drawAvoid = { runner?.areas ?? [] }
            remote.onLost = { text in runner?.connectionLost(text) }
            return remote
        }
        let words = DesktopInterruptWords.resolve(stopEntries: config.config.desktopControl.stopWords, waitEntries: config.config.desktopControl.waitWords).lists
        DesktopInterruptWords.current = words
        configToken = config.changes.observe {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let control = config.config.desktopControl
                    DesktopInterruptWords.current = DesktopInterruptWords.resolve(stopEntries: control.stopWords, waitEntries: control.waitWords).lists
                }
            }
        }
    }

    package func stop() {
        configToken = nil
        runner?.closeHelper()
    }
}
