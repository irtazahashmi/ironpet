import Foundation
import IronPetKit
import Observation

/// Where the standalone phone keeps its choices. Provider, model and endpoint are not secret, so they sit in `UserDefaults`. Keys never do.
struct StandaloneSettings {
    private let defaults: UserDefaults
    static let routingKey = "standalone.routing"
    static let progressKey = "standalone.onboarding"
    static let answersKey = "standalone.aboutYou"
    static let petKey = "standalone.pet"
    static let petNameKey = "standalone.petName"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var routing: ModelRouting {
        get { defaults.data(forKey: Self.routingKey).flatMap { try? JSONDecoder().decode(ModelRouting.self, from: $0) } ?? ModelRouting() }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.routingKey) }
    }

    var onboarding: OnboardingProgress? {
        get { defaults.data(forKey: Self.progressKey).flatMap { try? JSONDecoder().decode(OnboardingProgress.self, from: $0) } }
        nonmutating set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.progressKey) }
    }

    /// The chosen pet's id and the name the user gave it. Ghost is the default, as on the Mac.
    var petID: String {
        get { defaults.string(forKey: Self.petKey) ?? "ghost" }
        nonmutating set { defaults.set(newValue, forKey: Self.petKey) }
    }

    var petName: String {
        get { defaults.string(forKey: Self.petNameKey).flatMap { $0.isEmpty ? nil : $0 } ?? "Ghost" }
        nonmutating set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.petNameKey) }
    }

    var aboutYou: [AboutYouQuestion: AboutYouAnswer] {
        get {
            let raw = defaults.data(forKey: Self.answersKey).flatMap { try? JSONDecoder().decode([String: AboutYouAnswer].self, from: $0) } ?? [:]
            return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in AboutYouQuestion(rawValue: key).map { ($0, value) } })
        }
        nonmutating set { defaults.set(try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) })), forKey: Self.answersKey) }
    }
}

/// The agent on a phone that runs on its own: the same loop and tools as the paired phone's agent, with the inbox and the memory kept on
/// the phone. It needs no Mac, no socket and no pairing.
@MainActor @Observable
final class StandaloneAgentModel {
    private(set) var messages: [PhoneAgentModel.Message] = []
    private(set) var isRunning = false
    private(set) var routing: ModelRouting
    private(set) var inboxCount = 0

    @ObservationIgnored let keys: any AgentKeyStoring
    @ObservationIgnored let composio: PhoneComposioModel
    @ObservationIgnored let approvals = ComposioApprovalCenter()
    @ObservationIgnored let memory: LocalMemory
    @ObservationIgnored let inbox: PhoneInbox
    @ObservationIgnored let settings: StandaloneSettings
    @ObservationIgnored private let transport: any AgentTransport
    @ObservationIgnored private let fetcher: any WebFetching
    @ObservationIgnored private let calendar: any DeviceCalendarHost
    @ObservationIgnored private var history: [AgentTurn] = []
    @ObservationIgnored private var task: Task<Void, Never>?

    init(keys: any AgentKeyStoring = KeychainAgentKeyStore(), composio: PhoneComposioModel? = nil, settings: StandaloneSettings = StandaloneSettings(), directory: URL = StandaloneAgentModel.defaultDirectory,
         transport: any AgentTransport = URLSessionAgentTransport(), fetcher: any WebFetching = URLSessionWebFetcher(), calendar: any DeviceCalendarHost = EventKitCalendar()) {
        self.keys = keys
        self.composio = composio ?? PhoneComposioModel()
        self.settings = settings
        self.transport = transport
        self.fetcher = fetcher
        self.calendar = calendar
        routing = settings.routing
        memory = LocalMemory(store: JSONFileStore(url: directory.appendingPathComponent("standalone-memory.json"), empty: []))
        inbox = PhoneInbox(store: MemoryInboxQueueStore(), remote: LocalInboxRemote(store: JSONFileStore(url: directory.appendingPathComponent("standalone-inbox.json"), empty: [])))
    }

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// The chat can answer once the provider it uses has a key (and, for a compatible endpoint, a base URL).
    var canChat: Bool { Self.ready(routing.chat, keys: keys) }

    static func ready(_ config: AgentConfig, keys: any AgentKeyStoring) -> Bool {
        guard keys.hasKey(for: config.provider), !config.model.isEmpty else { return false }
        return config.provider != .compatible || ChatCompletionsAdapter.endpoint(baseURL: config.baseURL) != nil
    }

    // MARK: Settings

    func setRouting(_ next: ModelRouting) {
        routing = next
        settings.routing = next
    }

    func saveKey(_ key: String, for provider: AgentProvider) throws { try keys.setKey(key, for: provider) }

    // MARK: Conversation

    func send(_ text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !isRunning else { return }
        guard canChat else {
            messages.append(.init(role: .error, text: "Connect a provider with an API key and a model in Settings first."))
            return
        }
        messages.append(.init(role: .user, text: message))
        messages.append(.init(role: .assistant, text: ""))
        isRunning = true
        let config = routing.config(for: .chat)
        let history = history
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let added = try await self.makeLoop().run(message, history: history, config: config) { event in
                    Task { @MainActor [weak self] in self?.apply(event) }
                }
                await MainActor.run {}
                if !Task.isCancelled { self.history = history + added }
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch {
                self.messages.append(.init(role: .error, text: error.localizedDescription))
            }
            self.dropEmptyAssistantRow()
            self.isRunning = false
            self.inboxCount = (try? await self.inbox.items().count) ?? 0
        }
    }

    func cancelRun() { approvals.answer(false); task?.cancel() }

    func newConversation() {
        approvals.answer(false)
        task?.cancel()
        history = []
        messages = []
    }

    /// Saves what the user said about themselves as memory pages the agent reads later.
    func saveAboutYou(_ answers: [AboutYouQuestion: AboutYouAnswer]) -> Int {
        var saved = 0
        for question in AboutYouQuestion.allCases {
            guard let answer = answers[question], !answer.isEmpty else { continue }
            _ = memory.write(title: "About me: \(question.rawValue)", body: answer.fact(for: question))
            saved += 1
        }
        return saved
    }

    func makeLoop() -> AgentLoop {
        var tools: [any AgentTool] = InboxTools.all(inbox) + MemoryTools.all(memory) + [MemoryWriteTool(memory), DateTimeTool(), WebFetchTool(fetcher)]
            + CalendarTools.all(calendar) + [PhoneAgentSkills.LoadTool(PhoneAgentSkills.bundled)]
        // The app tools exist only while Composio is signed in, so the model is never offered a tool that would fail at once.
        let hasApps = composio.isSignedIn
        if hasApps { tools += ComposioTools.all(PhoneComposioCalls(model: composio), approver: approvals) }
        return AgentLoop(transport: transport, keys: keys, tools: tools, system: PhoneAgentPrompt.system(skills: PhoneAgentSkills.bundled, name: settings.petName, standalone: true, apps: hasApps))
    }

    private func apply(_ event: AgentLoopEvent) {
        switch event {
        case .text(let piece):
            if messages.last?.role == .assistant { messages[messages.count - 1].text += piece } else { messages.append(.init(role: .assistant, text: piece)) }
        case .toolStarted(let name):
            dropEmptyAssistantRow()
            messages.append(.init(role: .tool, text: PhoneAgentModel.toolLabel(name)))
        case .toolFinished:
            messages.append(.init(role: .assistant, text: ""))
        }
    }

    private func dropEmptyAssistantRow() {
        while let last = messages.last, last.role == .assistant, last.text.isEmpty { messages.removeLast() }
    }
}
