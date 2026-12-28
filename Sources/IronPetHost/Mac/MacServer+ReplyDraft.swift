import AppKit
import Combine
import IronPetCore
import IronPetHostKit
import IronPetKit
import IronPetServer

/// Reply drafts on the Mac server. The desktop app registers the shortcut and draws the overlay. Its press reaches `press()` through
/// `POST /v1/reply-draft/press`, and `GET /v1/reply-draft` says what the overlay shows. The reading of the focused field, the privacy checks,
/// the prompt, the agent and the write-back are the Swift app's own `ReplyDraftController`, which `AppDelegate` builds with the same
/// dependencies: `replyDraftContext`, `replyDraftVoice`, `draftReply` and `replyDraftPrivacy` are the references.
@MainActor
package final class MacServerReplyDraft: ReplyDraftRemote {
    /// How long a message stays up, as the Swift app's overlay keeps it.
    package static let messageSeconds: Double = 6

    /// The extension `MacHostExtras` registers. `configure` is what tests use to put fakes into the dependencies.
    package static func hostExtension(configure: @escaping @MainActor (inout ReplyDraftController.Dependencies) -> Void = { _ in }) -> HostApp.Extension {
        let engine = MacServerReplyDraft()
        return HostApp.Extension(name: "reply-draft", startup: { host in engine.start(on: host, configure: configure) },
                                 shutdown: { _ in engine.stop() })
    }

    package private(set) var controller: ReplyDraftController?
    private var subscription: AnyCancellable?
    private var dismiss: Task<Void, Never>?
    private var seq = 0
    private weak var host: HostApp?

    package init() {}

    package func start(on host: HostApp, configure: @MainActor (inout ReplyDraftController.Dependencies) -> Void = { _ in }) {
        guard controller == nil else { return }
        var dependencies = Self.dependencies(host: host)
        configure(&dependencies)
        let controller = ReplyDraftController(privacy: { Self.privacy() }, dependencies: dependencies)
        self.controller = controller
        self.host = host
        subscription = controller.$state.sink { [weak self] state in
            // `@Published` sends before it stores, so the next turn of the run loop sees the settled state.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.changed(state) } }
        }
        host.server.replyDraft = self
    }

    package func stop() {
        dismiss?.cancel()
        controller?.close()
        subscription = nil
        controller = nil
        host?.server.replyDraft = nil
        host = nil
    }

    private func changed(_ state: ReplyDraftController.State) {
        seq += 1
        dismiss?.cancel()
        guard case .message(let text) = state else { return }
        dismiss = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.messageSeconds))
            guard !Task.isCancelled, let self, case .message(let shown)? = controller?.state, shown == text else { return }
            controller?.close()
        }
    }

    // MARK: ReplyDraftRemote

    package func press() { controller?.press() }

    package func cancel() { controller?.cancel() }

    package func status() -> [String: Any] {
        var object: [String: Any] = ["seq": seq, "state": "idle", "anchor": NSNull()]
        switch controller?.state ?? .idle {
        case .idle: break
        case .working: object["state"] = "working"
        case .message(let text):
            object["state"] = "message"
            object["message"] = text
        }
        if let frame = controller?.anchorFrame, let primary = NSScreen.screens.first {
            // The controller measures from the bottom left, as AppKit does. The desktop app draws from the top left of the primary screen.
            object["anchor"] = ["x": Double(frame.minX), "y": Double(primary.frame.height - frame.maxY), "width": Double(frame.width), "height": Double(frame.height)]
        }
        return object
    }

    // MARK: Dependencies

    private static func privacy() -> CapturePrivacy {
        let privacy = MacServerCapture.current?.service?.privacy ?? fallbackPrivacy
        privacy.setExcluded(ConfigStore.shared.config.screenCapture.excludedApps)
        return privacy
    }

    private static let fallbackPrivacy = CapturePrivacy()

    /// The dependencies the Swift app builds in `AppDelegate.replyDraft`, with the server's own store, API and agent spawner.
    package static func dependencies(host: HostApp) -> ReplyDraftController.Dependencies {
        let api = host.api, spawner = host.spawner
        var dependencies = ReplyDraftController.Dependencies()
        dependencies.context = { [weak api] in context(for: $0, api: api) }
        dependencies.identity = { [weak api] in api?.memory?.userIdentity() ?? UserIdentity() }
        dependencies.voice = { [weak api] kind, app, title, url, conversation in
            ReplyVoice.block(store: MacServerCapture.current?.service?.store, captureEnabled: ConfigStore.shared.config.screenCapture.enabled,
                             privacy: privacy(), app: app, windowTitle: title, url: url, conversation: conversation, kind: kind,
                             rules: api?.writingStyle.list() ?? [])
        }
        dependencies.tone = { [weak api] kind in (try? api?.prompts.get(kind.promptId))?.text ?? "" }
        dependencies.draft = { [weak api] prompt in
            guard let api else { return .failure(ReflectionError("ironpet is closing")) }
            return await draft(prompt, api: api, spawner: spawner)
        }
        dependencies.deliver = { text, target in
            await DictationDelivery(focus: AXFocusReader(), board: .general, sendPaste: PasteKeystroke.send).deliver(text, replacing: target)
        }
        dependencies.recordDraft = { draft in
            guard ConfigStore.shared.config.screenCapture.enabled, let store = MacServerCapture.current?.service?.store else { return }
            // The agent took a while: capture may have been paused, the screen locked or the app excluded since the checks ran.
            let privacy = privacy()
            guard privacy.checkApp(draft.app) == nil, !privacy.isPrivateWindow(app: draft.app, title: draft.title) else { return }
            Task.detached(priority: .utility) { store.recordReplyDraft(draft) }
        }
        dependencies.recordRun = { run in
            guard let store = MacServerCapture.current?.service?.store else { return }
            let enabled = ConfigStore.shared.config.screenCapture.enabled, privacy = privacy()
            Task.detached(priority: .utility) { store.keepReplyRun(run, captureEnabled: enabled, privacy: privacy) }
        }
        return dependencies
    }

    /// What ironpet knows about the user and the people in the conversation: memory notes, open tasks and, when screen capture has
    /// stored any, recent screen text. Only stored data is read; nothing new is captured.
    private static func context(for conversation: String, api: IronPetAPI?) -> String {
        let memory = EntityMemoryStore.shared
        let config = ConfigStore.shared.config
        let names = ReplyDraft.names(in: conversation)
        let lowerNames = names.map { $0.lowercased() }
        let tasks = (api?.tasks.suggestions ?? []).filter { item in
            let text = (item.title + " " + (item.waitingOn ?? "")).lowercased()
            return lowerNames.contains { text.contains($0) }
        }.prefix(5).map(\.title)
        var screen: [String] = []
        if config.screenCapture.enabled, let store = MacServerCapture.current?.service?.store {
            for name in names { screen += store.search(name, limit: 2).map(\.snippet) }
        }
        let own = ReplyDraft.userNames(fullName: NSFullUserName(), configured: config.replyDraft.myNames, identity: api?.memory?.userIdentity() ?? UserIdentity())
        return ReplyDraft.contextBlock(me: memory.draftRecall(naming: conversation, bytes: 1_500, ownNames: own),
                                       people: memory.recall(.people, project: nil, bytes: 2_000, naming: conversation),
                                       tasks: Array(tasks), screen: Array(screen.prefix(4)))
    }

    /// The agent picked in Settings (else the active one) drafts the reply: a tool-less turn on the picked model, else its cheap model.
    private static func draft(_ prompt: String, api: IronPetAPI, spawner: ProcessSpawner) async -> Result<String, ReflectionError> {
        let id = api.chats.activeAgentID
        let kind = api.agentRecords?.registry.list().first { $0.id == id }?.agentCli ?? api.chats.session(for: id)?.agent.id
        guard let kind else { return .failure(ReflectionError("no agent is set up")) }
        let reader = ConfigStore.shared.config.replyDraft.reader(chatAgent: kind)
        return await ReflectionAgent.run(prompt: prompt, reader: reader, spawner: spawner, scratch: "reply-draft", feature: .replyDraft,
                                         refusal: "\(PetName.current)'s reply draft only answers", settings: "General", timeout: 60)
    }
}
