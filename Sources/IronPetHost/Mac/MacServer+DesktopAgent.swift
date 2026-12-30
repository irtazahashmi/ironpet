import AppKit
import Foundation
import ImageIO
import IronPetCore
import IronPetHostKit
import IronPetKit
import os

/// The voice agent that controls the Mac, on the Mac server. The engine is the Swift app's: `DesktopAgent` with the Live adapters
/// (Accessibility, the screen feed, the recorder, the clipboard). `DesktopAgentRunner` carries one request from a recording the desktop
/// app posts to the end and publishes what the avatar, the card and the marker should show. The desktop app draws them.
///
/// The Swift app builds the same pieces in `AppDelegate.setUpDesktopControl` and `setUpDesktopAgent`. The same service also gives the
/// server's agents the `desktop_*` tools under the names the Swift app uses.
@MainActor
private final class RunnerHolder { var runner: DesktopAgentRunner? }

@MainActor
package final class MacServerDesktopAgent {
    /// What a test replaces. The defaults are the Live adapters.
    @MainActor
    package struct Dependencies {
        package var ax: DesktopAX = LiveDesktopAX()
        package var opener: DesktopOpener = LiveDesktopOpener()
        package var capturer: DesktopCapturer = LiveDesktopCapturer()
        package var clipboard: DesktopClipboard = LiveDesktopClipboard()
        package var recorder: DesktopRecorder = LiveDesktopRecorder()
        package var launcher: DesktopAppLauncher = LiveDesktopAppLauncher()
        package var feed: DesktopScreenFeed? = LiveScreenFeed()
        /// Makes the model of a request. Nil uses the provider the Desktop agent settings choose.
        package var provider: (() -> DesktopModelProvider?)?
        /// Turns a recording into words. Nil uses the speech engine the Desktop agent settings choose.
        package var transcribe: ((Data, String) async throws -> String)?
        /// Watches the user's own keys and mouse while a request runs.
        package var watchInput = true
        package var locked: () -> Bool = MacServerDesktopAgent.screenLocked
        /// Where a line for the helper log goes: ironpet's log, as the Mac app writes it. A test replaces it.
        package var log: (String) -> Void = { line in Logger(subsystem: "com.ironpet", category: "desktop-agent").notice("\(line, privacy: .public)") }

        package init() {}
    }

    @MainActor
    package static func hostExtension(capture: MacServerCapture, dependencies: Dependencies? = nil) -> HostApp.Extension {
        let agent = MacServerDesktopAgent(capture: capture, dependencies: dependencies ?? Dependencies())
        return HostApp.Extension(name: "desktop-agent", startup: { host in agent.start(on: host) }, shutdown: { _ in agent.stop() })
    }

    package private(set) var runner: DesktopAgentRunner?
    package private(set) var service: DesktopService?
    private let capture: MacServerCapture
    private let dependencies: Dependencies
    private let codex = DesktopCodexServer(launcher: ProcessDesktopCodexLauncher())
    private var holder: RunnerHolder?
    private weak var agentAPI: DesktopAgentAPI?
    private var monitor: MacInputMonitor?
    private var quiet: DesktopModeQuiet?
    private var cachedSaver: (key: String, saver: DesktopFrameSaver?)?
    private var configToken: ChangeToken?

    package init(capture: MacServerCapture, dependencies: Dependencies? = nil) {
        self.capture = capture
        self.dependencies = dependencies ?? Dependencies()
    }

    package static func screenLocked() -> Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    // MARK: Start

    package func start(on host: HostApp) {
        guard runner == nil else { return }
        let config = ConfigStore.shared
        let api = host.api
        var shared = DesktopService.Dependencies(privacy: capture.service?.privacy ?? CapturePrivacy())
        shared.ax = dependencies.ax
        shared.opener = dependencies.opener
        shared.capturer = dependencies.capturer
        shared.clipboard = dependencies.clipboard
        shared.recorder = dependencies.recorder
        // Pictures an earlier run left in the temporary folder go now.
        shared.captureFiles.sweepLeftovers()
        shared.enabled = { config.config.desktopControl.enabled }

        let holder = RunnerHolder()
        self.holder = holder
        // What the click lands on must never be the desktop app's own card, which the app reports when it moves.
        shared.ownPanels = { [weak holder] in
            let read: () -> [DesktopRect] = { MainActor.assumeIsolated { holder?.runner?.areas ?? [] } }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        shared.ownWindows = {
            let read: () -> [DesktopOwnWindow] = { MainActor.assumeIsolated { OwnWindowRegistry.shared.windows() } }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        shared.hideOwnWindow = { number in
            let hide: () -> Void = { MainActor.assumeIsolated { _ = OwnWindowRegistry.shared.hide(number: number) } }
            if Thread.isMainThread { hide() } else { DispatchQueue.main.sync(execute: hide) }
        }
        shared.pointerMoved = { [weak holder] point in
            DispatchQueue.main.async { MainActor.assumeIsolated { holder?.runner?.pointerMoved(point) } }
        }
        shared.approve = { [weak holder] request in
            let question = request.runsOn.map { "\(request.title) (runs on \($0))" } ?? request.title
            return await holder?.runner?.askApproval(request.detail.isEmpty ? question : "\(question)\n\(request.detail)") ?? false
        }
        // The agent's own service never asks: the agent asks on the card itself. The tools of other agents ask through the same card.
        var agentDependencies = shared
        agentDependencies.approve = { _ in false }
        agentDependencies.screenFeed = dependencies.feed
        let screen = ServiceDesktopScreen(service: DesktopService(agentDependencies), launcher: dependencies.launcher)
        screen.elementListOn = { config.config.desktopControl.elementList }
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [weak screen] in screen?.appExists($0) ?? false }))
        agent.fastPath.appNameContinues = { [weak screen] in screen?.appNameContinues($0) ?? false }
        agent.fastPath.removesFillers = { config.config.voice.removeFillerWords }
        agent.frameSaverProvider = { [weak self] in self?.frameSaver(setting: config.config.desktopControl.saveFramesFolder) }
        agent.clearCaptures = { [files = shared.captureFiles] in files.deleteAll() }
        agent.taskStarted = { [feed = dependencies.feed] in feed?.taskStarted() }
        agent.taskEnded = { [feed = dependencies.feed] in feed?.taskEnded() }
        agent.triggers = DesktopTriggerRules(file: Paths.root.appendingPathComponent("desktop-triggers.json"))
        agent.locked = dependencies.locked
        agent.makeProvider = { [weak self, weak agent] in
            guard let self else { return nil }
            if let provider = dependencies.provider { return provider() }
            #if DEBUG
            if let scripted = ScriptedDesktopProvider() { return scripted }
            #endif
            switch DesktopProviders(keys: BuiltinAgent.keys, transport: URLSessionDesktopTransport(), codex: codex).resolve(config.config.desktopControl) {
            case .ready(let provider): return provider
            case .missing(let problem):
                agent?.missingKey = problem
                return nil
            }
        }

        let runner = DesktopAgentRunner(agent: agent, config: { config.config })
        holder.runner = runner
        // The words that stop and pause a task are read from the config at launch and after every change, as the Mac app does.
        applyInterruptWords(config.config, log: false)
        configToken = config.changes.observe { [weak self] in
            // `ConfigStore` publishes before it stores, so the new value is read on the next main-actor turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyInterruptWords(config.config, log: true) } }
        }
        // The `draw` tool's marks go to the runner, which publishes them for the desktop app to draw. They keep out of the app's card.
        screen.drawSink = { [weak runner] shapes, message, window, app in
            MainActor.assumeIsolated { runner?.drawing(shapes, message: message, window: window, app: app) }
        }
        screen.drawAvoid = { [weak runner] in MainActor.assumeIsolated { runner?.areas ?? [] } }
        runner.transcribe = dependencies.transcribe ?? { [secrets = host.secretStore, keys = host.apiKeys] clip, _ in
            try await Self.transcribe(clip, config: config.config.desktopControl, voiceKey: VoiceKey(store: secrets, keys: keys))
        }
        self.runner = runner
        agent.modeOn = { false }
        agent.onState = { [weak self, weak runner] state in
            runner?.stateChanged(state)
            self?.stateIdle = state == .idle
            self?.inputWatch()
        }
        runner.onInkShown = { [weak self] shown in
            self?.inkShowing = shown
            self?.inputWatch()
        }
        runner.displays = { Self.displayFrames() }

        let tools = DesktopService(shared)
        service = tools
        api.attach(desktop: tools)
        api.attach(desktopAgent: runner)
        agentAPI = api.desktopAgent
        // A desktop app on another computer gets a screen that calls its tools. The drawing, the card and the marker go through the same
        // runner, so they look as they do for the server's own computer, at the positions the app reported.
        api.desktopAgent?.makeRemoteScreen = { [weak runner] calls in
            let remote = DeviceDesktopScreen(device: calls)
            remote.drawSink = { shapes, message, window, app in runner?.drawing(shapes, message: message, window: window, app: app) }
            remote.drawAvoid = { runner?.areas ?? [] }
            remote.onLost = { text in runner?.connectionLost(text) }
            return remote
        }
        let quiet = DesktopModeQuiet(locked: dependencies.locked,
                                     meetingRecording: { MacServerMeetings.recorder?.isRecording == true },
                                     ignoredMicApps: { config.config.meetings.ignoredMicApps })
        self.quiet = quiet
        api.desktopAgent?.quiet = { quiet.quiet() }
        api.desktopAgent?.quietStopped = { quiet.stop() }
        api.desktop?.runTask = { [weak runner] task in await runner?.runForChat(task) }
        api.desktop?.closeHelper = { [weak runner] _ in runner?.closeHelper() ?? false }
        api.desktop?.modeOn = { false }
        api.desktop?.isAskingMain = { false }
        api.desktop?.isLocked = dependencies.locked
        api.desktop?.activity = agent.activity
        api.desktop?.triggerStore = agent.triggers
    }

    /// Sets `DesktopInterruptWords.current` from the config's two lists, cleaned the way the Mac's field cleans them. A change writes its
    /// counts to the Helper log, never the words.
    package func applyInterruptWords(_ config: Config, log: Bool) {
        let words = DesktopInterruptWords.resolve(stopEntries: config.desktopControl.stopWords, waitEntries: config.desktopControl.waitWords).lists
        if log, let line = DesktopInterruptWords.changeLine(from: DesktopInterruptWords.current, to: words) { dependencies.log(line) }
        DesktopInterruptWords.current = words
    }

    package func stop() {
        configToken = nil
        runner?.closeHelper()
        quiet?.stop()
        monitor?.stop()
        monitor = nil
        let codex = codex
        Task { await codex.shutdown() }
    }

    private var stateIdle = true
    private var inkShowing = false

    /// Whether the user's own input is watched: while a request runs, and while marks show with nothing running, so a scroll clears them.
    package nonisolated static func watchesInput(idle: Bool, inkShowing: Bool) -> Bool { !idle || inkShowing }

    /// The displays in global top-left points, the space of the accessibility points.
    private static func displayFrames() -> [DesktopRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).map {
            let rect = CGDisplayBounds($0)
            return DesktopRect(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
        }
    }

    private func inputWatch() {
        guard dependencies.watchInput else { return }
        // A run that acts on another computer pauses on that computer's input, which its desktop app reports (`POST /v1/desktop-agent/input`).
        // The server's own keys and mouse say nothing about it, so the tap stays off.
        if Self.watchesInput(idle: stateIdle, inkShowing: inkShowing), agentAPI?.runsOnAnotherComputer != true {
            if monitor == nil {
                monitor = MacInputMonitor { [weak self] event, data in
                    guard let self else { return }
                    if let api = agentAPI { api.receiveOnServer(event, userData: data) } else { runner?.receive(event, userData: data) }
                }
            }
            monitor?.start()
        } else {
            monitor?.stop()
        }
    }

    // MARK: Speech and pictures

    /// The words of a recorded request: Parakeet on this Mac, or the speech server the Desktop agent settings name.
    package static func transcribe(_ clip: Data, config: Config.DesktopControl, voiceKey: VoiceKey) async throws -> String {
        switch DesktopSTT.engine(for: config) {
        case .device:
            return try await Transcriber(baseURL: "", model: "", apiKey: nil, timeout: 30, onDevice: OnDeviceSpeech.shared, onDeviceModel: .parakeetUltra).transcribe(wav: clip)
        case .server(let baseURL, let model):
            if let problem = DesktopSTT.problem(.server(baseURL: baseURL, model: model), parakeet: .ready) { throw DesktopAgentRunnerError.failed(problem) }
            let key = DesktopSpeechKey.load(picked: APIKeys.live.selectedValue(for: .desktopSpeech), voiceKey: voiceKey)
            return try await Transcriber(baseURL: baseURL, model: model, apiKey: key, timeout: 30, usageFeature: .desktopTranscription).transcribe(wav: clip)
        }
    }

    private func frameSaver(setting: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> DesktopFrameSaver? {
        let key = (environment[DesktopFrameSaver.variable] ?? "") + "\u{0}" + setting
        if let cachedSaver, cachedSaver.key == key { return cachedSaver.saver }
        let saver = DesktopFrameSaver.folder(setting: setting, environment: environment).map { DesktopFrameSaver(folder: $0, png: { Self.png($0) }) }
        cachedSaver = (key, saver)
        return saver
    }

    private nonisolated static func png(_ picture: DesktopPicture) -> Data? {
        guard let source = CGImageSourceCreateWithData(picture.data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
