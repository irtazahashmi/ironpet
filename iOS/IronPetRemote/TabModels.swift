import Foundation
import IronPetKit
import Observation
import SwiftUI
import UIKit

/// Runs a reload once a burst of events under one key has settled for 300 ms. A replay of many events, or a burst of one kind, reads each
/// screen once instead of once per event, which is how the Mac's rate limit gets hit.
@MainActor
final class EventDebouncer {
    private var pending: [String: Task<Void, Never>] = [:]

    func run(_ key: String, _ work: @escaping @MainActor () async -> Void) {
        pending[key]?.cancel()
        pending[key] = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await work()
        }
    }

    /// Drops the read waiting under `key`, for a caller that has just read it itself.
    func cancel(_ key: String) {
        pending.removeValue(forKey: key)?.cancel()
    }

    func cancelAll() {
        for task in pending.values { task.cancel() }
        pending = [:]
    }
}

/// What every tab model does with the event socket: read it until `stop()`, reload when it opens or resyncs, and drop the token on a 401.
/// Every request goes through `read` or `run`, which report to `network`, so no screen keeps an error of its own or retries by itself.
@MainActor @Observable
class SocketModel {
    /// Event-driven reloads go through this, so a burst reads each screen once. Cancelled on `stop()`.
    @ObservationIgnored let debouncer = EventDebouncer()
    @ObservationIgnored let client: IronPetClient
    @ObservationIgnored let events: any EventSignalSource
    @ObservationIgnored var onUnauthorized: () -> Void
    @ObservationIgnored let network: NetworkHealth
    /// The pet's name for notices such as "Sent to Mochi". The owner of the model sets it to read the current name.
    @ObservationIgnored var petName: () -> String = { PetDisplayName.unnamed }
    /// True while edits made on the phone wait in the queue for the server. The screens that show those edits read the phone's cache
    /// then, because the server does not have them yet. The owner of the model sets it from the queue; it reads as false by default.
    @ObservationIgnored var hasWaitingEdits: () -> Bool = { false }
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var reconnectListener: Task<Void, Never>?
    @ObservationIgnored private var readsWorked = 0
    @ObservationIgnored private var readsFailed = 0
    /// A line for a problem that is not the network, such as a photo the phone could not read. A failed request never sets it.
    var errorMessage: String?
    /// The error of the last request that failed, for a subclass that treats one status in its own way.
    @ObservationIgnored private(set) var lastError: Error?
    /// True once a read worked, so the screen has data to keep showing while the connection is down.
    var loaded = false
    /// The first load finished and nothing came back. The screen shows the full-page error with Retry, and only until a read works.
    private(set) var loadFailed = false
    /// A read in the last refresh failed, so an empty list may only mean the read did not work. "Nothing here" waits for a clean refresh.
    private(set) var lastRefreshFailed = false

    init(client: IronPetClient, events: any EventSignalSource, network: NetworkHealth? = nil, onUnauthorized: @escaping () -> Void) {
        self.client = client
        self.events = events
        self.network = network ?? NetworkHealth()
        self.onUnauthorized = onUnauthorized
    }

    /// Loads once, then follows the socket until `stop()`.
    func start() {
        guard listener == nil else { return }
        let signals = events.signals()
        listener = Task { [weak self] in
            for await signal in signals {
                guard let self else { return }
                await self.handle(signal)
            }
        }
        let reconnects = network.reconnects()
        reconnectListener = Task { [weak self] in
            for await _ in reconnects {
                guard let self else { return }
                await self.refresh()
            }
        }
        Task { await refresh() }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        debouncer.cancelAll()
        reconnectListener?.cancel()
        reconnectListener = nil
    }

    func refresh() async {
        let worked = readsWorked, failed = readsFailed
        await reload()
        // A cancelled load never read the Mac, so an empty list after it is not "no meetings". The load that follows sets `loaded`.
        // This checks the calling task, so a second refresh running at the same time cannot change the answer.
        guard !Task.isCancelled else { return }
        let nothingCame = readsFailed > failed && readsWorked == worked
        lastRefreshFailed = readsFailed > failed
        if !nothingCame { loaded = true }
        loadFailed = nothingCame && !loaded
    }

    /// The last failed request did not reach the server (no connection, a timeout, a 5xx). Valid right after a read returned nil.
    var couldNotReach: Bool { lastError.map(RequestRetry.isTransient) ?? false }

    /// The full-page error: the screen has never loaded, and the last try failed.
    var showsLoadError: Bool { loadFailed && !loaded }

    func handle(_ signal: EventSignal) async {
        switch signal {
        // The socket opening is the first proof that the Mac is there, so the connection state clears before the screens read.
        case .connected, .resync:
            network.reportAnswered(announce: false)
            await refresh()
        // The Mac replayed what this phone missed, so what the screen shows is current.
        case .resumed: network.reportAnswered(announce: false)
        case .disconnected: network.reportUnreachable()
        case .unauthorized: onUnauthorized()
        case .event(let event): await handle(event)
        }
    }

    /// Subclasses reload what an event changed.
    func handle(_ event: RemoteEvent) async {}

    /// Subclasses read their resource again.
    func reload() async {}

    /// Subclasses look at a failed request, for example to notice a Mac that is too old for this app.
    func didFail(_ error: Error) {}

    /// Reads a resource through the shared retry policy. A failure is not shown here: the screen keeps what it has and the strip speaks.
    /// `retriesTimeouts: false` is for a big read: a timeout there means the Mac is slow, and a second try only queues the same work again.
    @discardableResult
    func read<T>(retriesTimeouts: Bool = true, _ call: () async throws -> T) async -> T? { await perform(retrying: true, retriesTimeouts: retriesTimeouts, call) }

    /// Runs one request that changes something on the Mac, once. A retry could send it twice.
    @discardableResult
    func run<T>(_ call: () async throws -> T) async -> T? { await perform(retrying: false, call) }

    private func perform<T>(retrying: Bool, retriesTimeouts: Bool = true, _ call: () async throws -> T) async -> T? {
        do {
            let value = retrying
                ? try await RequestRetry.perform(network.retryPolicy, sleep: network.sleep, retriesTimeouts: retriesTimeouts, call)
                : try await call()
            readsWorked += 1
            if !retrying { errorMessage = nil }
            network.reportAnswered()
            return value
        } catch ClientError.unauthorized {
            onUnauthorized()
        } catch is CancellationError {
            // The app cancelled the request. It is not a failure to show.
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            readsFailed += 1
            lastError = error
            network.report(error)
            // A change the Mac refuses comes back in the Mac's own words ("cannot be changed from the phone"). That is an answer to what
            // the person asked for, not a network state. A failed read has nothing to say, so it stays quiet.
            if !retrying, case ClientError.api(_, _, let message) = error { errorMessage = message }
            didFail(error)
        }
        return nil
    }
}

/// The tabs of the app. Alerts, Automations, Meetings, Screen and Settings sit behind More.
enum AppTab: Hashable {
    case pet, chat, tasks, agents, more

    /// The tab to open for `tab`: the one the person had last, or Pet when that tab no longer exists. Agents goes when the Mac stops tracking agents.
    static func resolved(_ tab: AppTab, tracksAgents: Bool) -> AppTab { tab == .agents && !tracksAgents ? .pet : tab }

    /// The tab's icon, from the table the Mac's sidebar reads too.
    var symbol: String {
        switch self {
        case .pet: return SharedSymbols.pet
        case .chat: return SharedSymbols.chat
        case .tasks: return SharedSymbols.tasks
        case .agents: return SharedSymbols.agents
        case .more: return SharedSymbols.more
        }
    }

    /// A task (an older Mac still sends them) opens the Inbox, a session Agents. An alert or a meeting opens More, on `MoreDestination.destination(for:)`.
    static func tab(for target: TodayTarget) -> AppTab? {
        switch target.type {
        case .task: return .tasks
        case .session: return .agents
        case .alert, .meeting: return .more
        }
    }
}

/// The screens behind the More tab.
enum MoreDestination: Hashable {
    case alerts, automations, meetings, memory, screen, settings
    /// A memory page, by its `page_` ref. A link inside a page pushes the next one.
    case memoryPage(String)
    /// A user-defined dashboard, by its id.
    case dashboard(String)

    static func destination(for target: TodayTarget) -> MoreDestination? {
        switch target.type {
        case .alert: return .alerts
        case .meeting: return .meetings
        case .task, .session: return nil
        }
    }
}

// MARK: Pet

/// The Pet tab: the Mac's pet with its mood, badge, bubbles and tricks, drawn from the sheet in the asset cache. A paired phone reads the
/// state the Mac synced only while the Mac does not answer, so the screen shows the last known pet then. Tricks, bubble buttons and the
/// download of a sheet the cache lacks go to the Mac.
@MainActor @Observable
final class PetModel: SocketModel {
    private(set) var pet: RemotePet?
    private(set) var bubbles: [RemoteBubble] = []
    private(set) var atlas: Atlas?
    /// The mood the sprite plays. It follows `pet.mood` events and each full read.
    private(set) var mood = "idle"
    /// Set when a trick was sent, for a moment of feedback.
    var lastTrick: String?
    /// When the current mood started, so the sprite plays its row from the first frame.
    private(set) var moodStarted = Date()
    /// The picture the Mac uses as its chat background, when `background` is `custom`.
    private(set) var backgroundImage: UIImage?
    @ObservationIgnored let cache: AssetCache
    /// False in the demo, so its sample pet never reaches the Home Screen widget or a Live Activity.
    @ObservationIgnored var publishesPresence = true
    @ObservationIgnored private var spriteHash: String?
    @ObservationIgnored private var backgroundHash: String?

    /// The state the phone's database holds for the paired Mac. It shows when the Mac does not answer.
    @ObservationIgnored var local: CachedPet?
    /// True while the pet comes from the phone's copy. A Mac that answers again turns it off.
    private(set) var showsLocal = false
    /// The hashes of the sheet and the background the synced state names, which the cache may hold from an earlier download.
    @ObservationIgnored private var wantedSprite: String?
    @ObservationIgnored private var wantedBackground: String?
    @ObservationIgnored private var assetFetch: Task<Void, Never>?
    /// A line for the last trick or button that needed the Mac and did not get an answer.
    var notice: String?

    static let needsMac = "This needs your Mac, and it can't be reached now. Try again when it is back."
    /// What the screen says before the Mac synced its pet once.
    static let notSynced = "Your pet shows here after your Mac syncs it. Open the app while your Mac is reachable."

    init(client: IronPetClient, events: any EventSignalSource, cache: AssetCache, network: NetworkHealth? = nil, onUnauthorized: @escaping () -> Void) {
        self.cache = cache
        super.init(client: client, events: events, network: network, onUnauthorized: onUnauthorized)
    }

    /// The row the sprite plays now. A sheet without the row (a Codex sheet has no drinking or stretching) plays waving.
    var row: AtlasRow { PetAnimation.row(forMood: mood, in: atlas) }
    var followUp: AtlasRow? { PetAnimation.followUp(forMood: mood) }
    var badge: Int { pet?.badge ?? 0 }
    /// The Mac's chat background: a built-in id, `default` or `custom`.
    var backgroundID: String { pet?.background ?? ChatBackgrounds.defaultID }
    /// The Mac's accent colour for links and controls, or nil to keep the system blue.
    var accent: Color? {
        guard let pair = AccentColour.pair(of: pet) else { return nil }
        func ui(_ c: AccentColour) -> UIColor { UIColor(red: c.red, green: c.green, blue: c.blue, alpha: 1) }
        return Color(UIColor { $0.userInterfaceStyle == .dark ? ui(pair.dark) : ui(pair.light) })
    }

    override func reload() async {
        guard await reloadPet(applyMood: true) else {
            // The Mac did not answer. The screen shows the state it synced, and the Mac's pet comes back when it answers.
            if local != nil, couldNotReach { loadLocal() }
            return
        }
        await reloadBubbles()
        await syncAssets()
    }

    /// Reads the synced state. A sheet or background the cache does not hold yet is downloaded in the background, while the Mac answers.
    private func loadLocal() {
        let state = (try? local?.state()) ?? nil
        showsLocal = true
        pet = state?.pet
        bubbles = state?.bubbles ?? []
        if let state { setMood(state.pet.mood) }
        wantedSprite = state?.spriteHash
        wantedBackground = state?.backgroundHash
        applyCachedAssets()
        publishPresence()
        loaded = true
        let missing = [wantedSprite, wantedBackground].compactMap { $0 }.contains { cache.url(forHash: $0) == nil }
        if missing { fetchMissingAssets() }
    }

    /// Draws the sheet and the background the synced state names, from what the cache holds.
    private func applyCachedAssets() {
        if let hash = wantedSprite, hash != spriteHash, let data = cache.data(forHash: hash), let loaded = Atlas.load(data: data) {
            atlas = loaded
            spriteHash = hash
        }
        syncBackground(wantedBackground.flatMap { cache.url(forHash: $0) == nil ? nil : $0 })
    }

    private func fetchMissingAssets() {
        guard assetFetch == nil else { return }
        assetFetch = Task { [weak self] in
            guard let self else { return }
            _ = await self.read({ try await self.cache.sync(with: self.client) })
            self.assetFetch = nil
            self.applyCachedAssets()
        }
    }

    override func handle(_ event: RemoteEvent) async {
        switch event.kind {
        case RemoteEvent.petMood:
            if let id = event.id { setMood(id) }
            debouncer.run("pet") { [weak self] in await self?.reloadPet(applyMood: false) }
        case RemoteEvent.bubbleShown, RemoteEvent.bubbleDismissed:
            debouncer.run("bubbles") { [weak self] in await self?.reloadBubbles() }
        case RemoteEvent.assetsChanged:
            debouncer.run("assets") { [weak self] in
                await self?.reloadPet(applyMood: false)
                await self?.syncAssets()
            }
        // The Mac's background (and its accent colour) are part of the pet resource, so a change in the Mac's Settings shows at once.
        case RemoteEvent.alertsChanged, RemoteEvent.agentsChanged, RemoteEvent.settingsChanged:
            debouncer.run("pet") { [weak self] in await self?.reloadPet(applyMood: false) }
        default: break
        }
    }

    private func setMood(_ next: String) {
        guard next != mood else { return }
        mood = next
        moodStarted = Date()
    }

    /// Reads the pet. False when the Mac did not answer.
    @discardableResult
    func reloadPet(applyMood: Bool) async -> Bool {
        guard let fresh = await read({ try await self.client.pet() }) else {
            // A Mac that does not know the pet route is older than this phone app, which only an update on the Mac fixes.
            if case ClientError.api(404, _, _)? = lastError { network.raise(.macTooOld) }
            return false
        }
        showsLocal = false
        loaded = true
        pet = fresh
        if applyMood { setMood(fresh.mood) }
        publishPresence()
        return true
    }

    /// Keeps the Home Screen widget and Live Activity in sync with the Mac's pet.
    func publishPresence() {
        guard publishesPresence, let pet else { return }
        let snapshot = PetSnapshot(name: pet.name, mood: mood, badge: pet.badge)
        PetSnapshotStore.save(snapshot)
        PetPresence.update(snapshot)
    }

    func reloadBubbles() async {
        if let list = await read({ try await self.client.bubbles() }) { bubbles = list }
    }

    /// Fetches the manifest, downloads the sheet if its hash is new and decodes it. A sheet that is already loaded stays as it is.
    func syncAssets() async {
        guard let result = await read({ try await self.cache.sync(with: self.client) }) else { return }
        syncBackground(result.current["chat.background"])
        guard let hash = result.current["pet.sprite"], hash != spriteHash else { return }
        if let data = cache.data(forHash: hash), let loaded = Atlas.load(data: data) {
            atlas = loaded
            spriteHash = hash
        }
    }

    /// Decodes the Mac's custom background when its hash changes, at most 2400 px on the long side like the Mac does.
    private func syncBackground(_ hash: String?) {
        guard hash != backgroundHash else { return }
        backgroundHash = hash
        backgroundImage = hash.flatMap { cache.data(forHash: $0) }.flatMap { PastedImage.thumbnail(from: $0, longSide: 2400) }
    }

    func perform(trick: String) async {
        notice = nil
        if await run({ try await self.client.perform(trick: trick) }) != nil { lastTrick = trick } else { notice = failureNotice() }
    }

    func press(_ bubble: RemoteBubble, _ action: RemoteBubbleAction) async {
        notice = nil
        guard await run({ try await self.client.press(bubble: bubble.id, action: action.id) }) != nil else { notice = failureNotice(); return }
        // The Mac closed the bubble. The synced copy follows with the next sync, so the card goes now.
        if showsLocal { bubbles.removeAll { $0.id == bubble.id } } else { await reloadBubbles() }
    }

    /// An answer of the Mac in its own words, else that the Mac is needed.
    private func failureNotice() -> String {
        if let lastError, !RequestRetry.isTransient(lastError), let message = errorMessage { return message }
        return Self.needsMac
    }
}

// MARK: Agents

@MainActor @Observable
final class AgentsModel: SocketModel {
    private(set) var agents: [RemoteAgent] = []
    /// A session id to open once the tab shows, set when a Today item points at it.
    var pendingDetail: String?
    /// The answer to the last Ask Ghost, shown once.
    var notice: String?

    var needsInput: [RemoteAgent] { agents.filter { $0.status == .needsInput } }
    var running: [RemoteAgent] { agents.filter { $0.status == .running } }
    var finished: [RemoteAgent] { agents.filter { $0.status == .done || $0.status == .failed } }

    /// The sessions the phone's database holds for the paired Mac. They show when the Mac does not answer.
    @ObservationIgnored var local: CachedCodingSessions?
    /// True while the list comes from the phone's copy. A Mac that answers again turns it off.
    private(set) var showsLocal = false
    /// Where Mark as seen and Ask Ghost go. Nil goes to the model's own client.
    @ObservationIgnored var actions: IronPetClient?
    /// Sessions the person marked as seen. The copy on this phone still lists them until the next sync, so they stay hidden until then.
    @ObservationIgnored private var hidden: Set<String> = []

    static let needsMac = "This needs your Mac, and it can't be reached now. Try again when it is back."

    override func reload() async {
        if let list = await read({ try await self.client.agents() }) {
            showsLocal = false
            agents = list
        } else if let local, couldNotReach {
            // The Mac did not answer. The list is what the phone synced, until it does.
            let list = (try? local.list()) ?? []
            hidden.formIntersection(list.map(\.id))
            agents = list.filter { !hidden.contains($0.id) }
            showsLocal = true
            loaded = true
        }
    }

    override func handle(_ event: RemoteEvent) async {
        if event.kind == RemoteEvent.agentsChanged { debouncer.run("agents") { [weak self] in await self?.reload() } }
    }

    func detail(_ id: String) async -> RemoteAgent? {
        if showsLocal { return try? local?.get(id) }
        if let live = await read({ try await self.client.agent(id: id) }) { return live }
        return couldNotReach ? try? local?.get(id) : nil
    }

    /// Marks a finished session as seen on the Mac. It changes the Mac's list, so it needs the Mac: without an answer the session stays,
    /// and `notice` says why. Returns whether the Mac took it.
    @discardableResult
    func acknowledge(_ agent: RemoteAgent) async -> Bool {
        notice = nil
        let remote = actions ?? client
        guard await run({ try await remote.acknowledgeAgent(id: agent.id) }) != nil else { notice = failureNotice(); return false }
        hidden.insert(agent.id)
        await reload()
        return true
    }

    /// Asks Ghost on the Mac about a session. Ghost answers in the chat on the Mac, so it needs the Mac too.
    func ask(_ agent: RemoteAgent) async {
        notice = nil
        let remote = actions ?? client
        notice = await run({ try await remote.askAboutAgent(id: agent.id) }) != nil ? PetDisplayName.sentNotice(petName()) : failureNotice()
    }

    /// An answer of the Mac in its own words, else that the Mac is needed.
    private func failureNotice() -> String {
        if let lastError, !RequestRetry.isTransient(lastError), let message = errorMessage { return message }
        return Self.needsMac
    }
}

// MARK: Alerts

@MainActor @Observable
final class AlertsModel: SocketModel {
    private(set) var alerts: [RemoteAlert] = []
    var notice: String?

    /// The alerts the phone's database holds for the paired Mac. They show when the Mac does not answer, and while a dismissal waits in the queue.
    @ObservationIgnored var local: PhoneAlerts?
    /// True while the list comes from the phone's copy. A Mac that answers again, with the queue empty, turns it off.
    private(set) var showsLocal = false
    /// Where Ask Ghost goes. Nil goes to the model's own client.
    @ObservationIgnored var actions: IronPetClient?

    static let needsMac = "This needs your Mac, and it can't be reached now. Try again when it is back."

    override func reload() async {
        // A dismissal that waits in the queue is in the phone's copy and not yet on the Mac, whose list would bring the alert back.
        if let local, hasWaitingEdits() {
            showLocal(local)
            return
        }
        if let list = await read({ try await self.client.alerts() }) {
            showsLocal = false
            alerts = list
        } else if let local, couldNotReach {
            showLocal(local)
        }
    }

    private func showLocal(_ local: PhoneAlerts) {
        alerts = (try? local.list()) ?? []
        showsLocal = true
        loaded = true
    }

    override func handle(_ event: RemoteEvent) async {
        if event.kind == RemoteEvent.alertsChanged { debouncer.run("alerts") { [weak self] in await self?.reload() } }
    }

    /// Dismissing goes to the Mac. Without an answer it writes to the phone's database and the queue sends it with the next sync.
    func dismiss(_ alert: RemoteAlert) async {
        if !showsLocal, await run({ try await self.client.dismissAlert(id: alert.id) }) != nil { await reload(); return }
        guard let local, showsLocal || couldNotReach else { return }
        try? local.dismiss(alert.id)
        await reload()
    }

    func dismissAll() async {
        if !showsLocal, await run({ try await self.client.dismissAllAlerts() }) != nil { await reload(); return }
        guard let local, showsLocal || couldNotReach else { return }
        try? local.dismissAll()
        await reload()
    }

    /// Ghost answers in the chat on the Mac, so Ask Ghost needs the Mac.
    func ask(_ alert: RemoteAlert) async {
        notice = nil
        let remote = actions ?? client
        notice = await run({ try await remote.askAboutAlert(id: alert.id) }) != nil ? PetDisplayName.sentNotice(petName()) : failureNotice()
    }

    /// An answer of the Mac in its own words, else that the Mac is needed.
    private func failureNotice() -> String {
        if let lastError, !RequestRetry.isTransient(lastError), let message = errorMessage { return message }
        return Self.needsMac
    }
}

// MARK: Today

/// The brief and the recap, read again when anything they list changes.
@MainActor @Observable
final class TodayModel: SocketModel {
    enum Kind: String, CaseIterable { case brief, recap }

    var kind: Kind = .brief {
        didSet { if kind != oldValue { Task { await reload() } } }
    }
    private(set) var today: RemoteToday?

    /// The lists the phone's database holds for the paired Mac. They show when the Mac does not answer, and while edits wait in the queue.
    @ObservationIgnored var local: CachedToday?
    /// True while the lists come from the phone's copy.
    private(set) var showsLocal = false

    /// What the list says before the Mac synced it once. Every row opens a screen of the phone (`AppTab.tab(for:)`), so no row needs the Mac.
    static let notSynced = "Today shows here after your Mac syncs it. Open the app while your Mac is reachable."

    override func reload() async {
        let wanted = kind
        if let local, hasWaitingEdits() {
            showLocal(local, wanted)
            return
        }
        if let fresh = await read({ try await self.client.today(kind: wanted.rawValue) }) {
            guard wanted == kind else { return }
            showsLocal = false
            today = fresh
        } else if let local, couldNotReach, wanted == kind {
            showLocal(local, wanted)
        }
    }

    private func showLocal(_ local: CachedToday, _ wanted: Kind) {
        today = (try? local.today(kind: wanted.rawValue)) ?? nil
        showsLocal = true
        loaded = true
    }

    override func handle(_ event: RemoteEvent) async {
        switch event.kind {
        case RemoteEvent.suggestionsChanged, RemoteEvent.agentsChanged, RemoteEvent.alertsChanged, "meetings.changed":
            debouncer.run("today") { [weak self] in await self?.reload() }
        default: break
        }
    }
}
