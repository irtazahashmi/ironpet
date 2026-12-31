import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

package struct DashboardIDRequest: Codable, Equatable {
    package init(id: String) { self.id = id }
    package var id: String
}

package struct CreateDashboardRequest: Codable, Equatable {
    package init(id: String? = nil, title: String, icon: String? = nil, color: String? = nil, count: Bool? = nil,
                 capabilities: DashboardCapabilities? = nil, script: String, by: String = "user", host: String? = nil) {
        self.id = id
        self.title = title
        self.icon = icon
        self.color = color
        self.count = count
        self.capabilities = capabilities
        self.script = script
        self.by = by
        self.host = host
    }

    /// Made from the title when missing.
    package var id: String?
    package var title: String
    package var icon: String?
    package var color: String?
    package var count: Bool?
    package var capabilities: DashboardCapabilities?
    package var script: String
    package var by = "user"
    /// The node of the Mac that runs it, a Mac paired with this one. Nil is this Mac.
    package var host: String?
}

/// A nil field keeps its value.
package struct UpdateDashboardRequest: Codable, Equatable {
    package init(id: String, title: String? = nil, icon: String? = nil, color: String? = nil, count: Bool? = nil,
                 capabilities: DashboardCapabilities? = nil, script: String? = nil, by: String = "user", host: String? = nil) {
        self.id = id
        self.title = title
        self.icon = icon
        self.color = color
        self.count = count
        self.capabilities = capabilities
        self.script = script
        self.by = by
        self.host = host
    }

    package var id: String
    package var title: String?
    package var icon: String?
    package var color: String?
    package var count: Bool?
    package var capabilities: DashboardCapabilities?
    package var script: String?
    package var by = "user"
    /// Moves the dashboard to this Mac's node or a paired Mac's. Nil keeps the host.
    package var host: String?
}

/// Approve or deny what a dashboard asks for. `tokens` is the list the caller showed the user (`RemoteDashboard.pendingTokens`).
/// When it is not exactly what is undecided now, the call fails with `conflict` and decides nothing. Nil decides whatever is
/// undecided, for a caller that is the user at the Mac.
package struct DashboardDecisionRequest: Codable, Equatable {
    package init(id: String, tokens: [String]? = nil) {
        self.id = id
        self.tokens = tokens
    }

    package var id: String
    package var tokens: [String]?
}

package struct DashboardClickRequest: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package init(id: String, handler: String, value: String? = nil, secret: String? = nil) {
        self.id = id
        self.handler = handler
        self.value = value
        self.secret = secret
    }

    /// The request a client sends for an event of a field: a password travels as `secret` and never as `value`.
    package init(id: String, event: DashboardValueEvent) {
        self.init(id: id, handler: event.action, value: event.isSecret ? nil : event.value, secret: event.isSecret ? event.value : nil)
    }

    package var description: String {
        "DashboardClickRequest(id: \(id), handler: \(handler), value: \(value.map { "\"\($0)\"" } ?? "nil"), secret: \(secret == nil ? "nil" : "[password]"))"
    }

    package var debugDescription: String { description }

    package var id: String
    package var handler: String
    /// The text of a `TextField` or `Search`, for the handler of a value event. Nil for a click.
    package var value: String?
    /// The text of a `SecureField`, for its submit handler. Never logged or saved. The script gets a handle, not the text.
    package var secret: String?
    /// The longest text a value event carries, in characters. A longer one is refused.
    package static let maxValueLength = 10_000
}

/// The answer to the question a script is waiting on (`RemoteDashboardView.confirm`).
package struct DashboardAnswerRequest: Codable, Equatable {
    package init(id: String, confirm: String, yes: Bool) {
        self.id = id
        self.confirm = confirm
        self.yes = yes
    }

    package var id: String
    /// The id of the question, `DashboardConfirm.id`.
    package var confirm: String
    package var yes: Bool
}

/// A nil field keeps its value. The title is at most `DashboardTitle.maxLength` characters, the icon an SF Symbol name and the colour
/// one of `DashboardColors.names`.
package struct DashboardAppearanceRequest: Codable, Equatable {
    package init(id: String, title: String? = nil, icon: String? = nil, color: String? = nil) {
        self.id = id
        self.title = title
        self.icon = icon
        self.color = color
    }

    package var id: String
    package var title: String?
    package var icon: String?
    package var color: String?
}

/// Merges `data` (a JSON object) into a dashboard's storage. A null value removes the key.
package struct DashboardPostRequest: Codable, Equatable {
    package init(id: String, data: String, by: String = "user") {
        self.id = id
        self.data = data
        self.by = by
    }

    package var id: String
    package var data: String
    package var by = "user"
}

/// A dashboard in full, for the editor and for the pet.
package struct DashboardDetail: Codable, Equatable {
    package var dashboard: RemoteDashboard
    package var manifest: DashboardManifest
    package var script: String
    /// The saved state, as JSON text.
    package var data: String
    /// Why the folder on disk is not valid, when it is not.
    package var problem: String?
    /// The capabilities the user has not decided on yet.
    package var undecided: [String]
    /// False until the user was asked once. The sheet reads "Add dashboard" for a new one.
    package var decided: Bool
}

package struct DashboardData: Codable, Equatable {
    package var id: String
    package var title: String
    package var data: String
}

/// What a picture of a dashboard is drawn from, as plain values so the core needs no UI framework.
package struct DashboardPictureRequest: Sendable {
    package var id: String
    package var title: String
    package var root: DashboardNode
    /// The width of the whole picture in points.
    package var width: Double
    /// Nil fits the content.
    package var height: Double?
    /// light, dark or system.
    package var appearance: String

    package init(id: String, title: String, root: DashboardNode, width: Double, height: Double? = nil, appearance: String = "system") {
        self.id = id; self.title = title; self.root = root; self.width = width; self.height = height; self.appearance = appearance
    }
}

/// A PNG and its size in pixels, drawn at `scale` (1 or 2).
package struct DashboardPicture: Sendable {
    package var data: Data
    package var width: Int
    package var height: Int
    package var scale: Int

    package init(data: Data, width: Int, height: Int, scale: Int) {
        self.data = data; self.width = width; self.height = height; self.scale = scale
    }
}

/// The dashboards: small apps the user asks the pet for. A dashboard is a manifest and a script (`DashboardRuntime`) with its own
/// storage. The Mac runs the script and every client gets the finished view, so the phone draws the same dashboards.
///
/// This API is the only path to a dashboard's folder. The pet's tools, the remote API, an automation's `dashboard` action and the
/// window all go through it, and the capability check in `DashboardRuntime` applies to all of them.
@MainActor
package final class DashboardsAPI {
    /// What a script may read and change of IronPet's own data, and how a click reaches the chat.
    package struct Sources {
        package init(inbox: @escaping () -> [[String: Any]] = { [] }, alerts: @escaping () -> [[String: Any]] = { [] },
                     agents: @escaping () -> [[String: Any]] = { [] }, read: @escaping (_ name: String) -> Any = { _ in [] },
                     search: @escaping (_ name: String, _ query: String) -> Any = { _, _ in [] }, inboxDone: @escaping (String) throws -> Void = { _ in },
                     inboxRemove: @escaping (String) throws -> Void = { _ in },
                     change: @escaping (_ op: String, _ id: String, _ fields: [String: Any]) throws -> Any = { _, _, _ in throw APIError.unavailable("not available") },
                     prompt: @escaping (_ text: String, _ dashboard: String) async throws -> Void = { _, _ in },
                     spawner: ProcessSpawner = UnsupportedProcessSpawner()) {
            self.inbox = inbox
            self.alerts = alerts
            self.agents = agents
            self.read = read
            self.search = search
            self.inboxDone = inboxDone
            self.inboxRemove = inboxRemove
            self.change = change
            self.prompt = prompt
            self.spawner = spawner
        }

        package var inbox: () -> [[String: Any]]
        package var alerts: () -> [[String: Any]]
        package var agents: () -> [[String: Any]]
        /// `notifications`, `journal`, `time`, `automations` and `meetings`.
        package var read: (_ name: String) -> Any
        /// `memory` and `screen`.
        package var search: (_ name: String, _ query: String) -> Any
        package var inboxDone: (String) throws -> Void
        package var inboxRemove: (String) throws -> Void
        /// `inboxAdd`, `inboxEdit`, `alertDismiss`, `notificationRead`, `agentFocus` and `agentAcknowledge`. Returns what the script gets back.
        package var change: (_ op: String, _ id: String, _ fields: [String: Any]) throws -> Any
        /// Sends the pet a prompt the way a message typed in the chat is sent, marked as from this dashboard.
        package var prompt: (_ text: String, _ dashboard: String) async throws -> Void
        package var spawner: ProcessSpawner
    }

    /// A dashboards API with nothing in it, for a view that has no real one: a preview or a test.
    package static let unavailable = DashboardsAPI(store: DashboardStore(
        paths: DashboardPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-no-dashboards")), watch: false))

    /// Fires before anything this API reads changes.
    package let changes = ChangeSignal()
    package let store: DashboardStore
    /// Fires when the view of dashboard `id` may differ, not for a change to another dashboard. A dashboard added or removed fires
    /// every id. A page that shows one dashboard listens to this and not to `changes`.
    package func viewChanges(_ id: String) -> ChangeSignal { store.viewSignals.signal(id) }
    package var sources: Sources
    /// The host a script gets. Tests replace it.
    package var host: DashboardRuntime.Host?
    /// Which Mac runs each dashboard and how to reach it. A dashboard hosted on another Mac is only viewed from here.
    package var hosting = DashboardHosting.paired
    /// The host's own summary of each dashboard it runs that another Mac hosts: its approval, pending list and count. This Mac's
    /// `approvals.json` never decides for a dashboard it does not run.
    private var hostSummaries: [String: RemoteDashboard] = [:]
    /// Reads the view of a dashboard hosted elsewhere every few seconds while the Mac's window has it open.
    private var watchers: [String: Task<Void, Never>] = [:]
    private var watched: [String: RemoteDashboardView] = [:]
    /// How often the window re-reads a dashboard that another Mac runs. Tests shorten it.
    package var watchInterval: Duration = .seconds(2)

    private var forwarding: [ChangeToken] = []
    private var counts: [String: Int] = [:] {
        willSet { changes.send() }
    }
    private var countTask: Task<Void, Never>?

    /// Who has a class dashboard open. The Mac's window is `mac`; the phones are `remote`. Each pair has its own instance.
    private struct InstanceKey: Hashable {
        var id: String
        var session: String
    }

    nonisolated package static let macSession = "mac"
    nonisolated package static let remoteSession = "remote"
    private var instances: [InstanceKey: DashboardInstance] = [:]
    private var opening: [InstanceKey: Task<DashboardInstance, Error>] = [:]
    /// Keys closed while their instance was still starting. The instance stops once it has started.
    private var closedWhileOpening: Set<InstanceKey> = []
    private var classForm: [String: Bool] = [:]
    /// The question an object-form dashboard's handler waits on while a click runs. A class dashboard's instance holds its own.
    private var clickGates: [InstanceKey: ConfirmGate] = [:]
    /// The last tree each open class dashboard drew, to show beside a question while its script waits and cannot draw.
    private var lastRoots: [InstanceKey: DashboardNode] = [:]
    /// Everything the client shows of the last view each open class dashboard handed out, to tell a `cx.notify()` that changed
    /// nothing from one that did.
    private struct Shown: Equatable {
        var root: DashboardNode?
        var canGoBack: Bool
        var confirm: DashboardConfirm?
    }
    private var lastShown: [InstanceKey: Shown] = [:]
    /// The view drawn to find out whether a `cx.notify()` changed anything, kept for the `view()` that follows it. It is used once,
    /// and only while the instance and the data it drew from are as they were.
    private struct Fresh {
        var rendered: DashboardRuntime.Rendered
        var changeCount: Int
        var epoch: Int
        var at: Date
    }
    private var fresh: [InstanceKey: Fresh] = [:]
    /// Counts what a render reads: the store and the sources. A kept view from an older count is not used.
    private var epoch = 0
    private var checking: Set<InstanceKey> = []
    private var recheck: Set<InstanceKey> = []
    /// The last tree written to the change log for each dashboard, so an identical view is not encoded and compared again.
    private var lastLogged: [String: DashboardNode] = [:]
    /// The view each dashboard has queued for the change log and not heard back about.
    private var loggingNow: [String: DashboardNode] = [:]
    /// The time limit for each step of an instance, and the shortest timer. Tests shorten them.
    package var stepDeadline = DashboardRuntime.stepDeadline
    package var minTimerMilliseconds = DashboardRuntime.minTimerMilliseconds

    package init(store: DashboardStore, sources: Sources = Sources()) {
        self.store = store
        self.sources = sources
        forwarding = [store.changes.observe { [weak self] in
            self?.epoch += 1
            self?.changes.send()
            self?.scheduleCounts()
        }]
        scheduleCounts()
    }

    private func runtimeHost(gate: ConfirmGate? = nil, scope: String? = nil) -> DashboardRuntime.Host {
        var made = baseHost()
        if let gate { made.confirm = { gate.ask($0) } }
        if let scope {
            let secrets = secrets
            made.takeSecret = { secrets.take($0, scope: scope) }
        }
        return made
    }

    /// The passwords typed into `SecureField`s and not yet used by a command.
    package let secrets = DashboardSecrets()

    private func baseHost() -> DashboardRuntime.Host {
        if let host { return host }
        let sources = sources
        return .system(spawner: sources.spawner, read: { name in
            switch name {
            case "inbox": return sources.inbox()
            case "alerts": return sources.alerts()
            case "agents": return sources.agents()
            default: return sources.read(name)
            }
        }, search: sources.search, write: { op, id in
            do {
                if op == "inboxDone" { try sources.inboxDone(id) } else { try sources.inboxRemove(id) }
                return nil
            } catch { return error.localizedDescription }
        }, change: sources.change)
    }

    // MARK: Hosts

    /// Where the dashboard runs, from this Mac, with a client for the host. Reading the client may touch the Keychain, so the lists
    /// and summaries use `hostedElsewhere` instead.
    package func placement(_ id: String) -> DashboardPlacement {
        hosting.placement(host: store.dashboard(id)?.manifest.host)
    }

    /// The node and name of the Mac that runs the dashboard when that is not this one. Nil when this Mac runs it. Names are kept for
    /// a few seconds, as the lists ask for them on every redraw.
    private func hostedElsewhere(_ id: String) -> (node: String, name: String)? {
        guard let host = store.dashboard(id)?.manifest.host, let own = hosting.node(), host != own else { return nil }
        if let known = hostNames[host], Date().timeIntervalSince(known.at) < 5 { return (host, known.name) }
        let name = hosting.name(host)
        hostNames[host] = (name, Date())
        return (host, name)
    }

    private var hostNames: [String: (name: String, at: Date)] = [:]

    /// True when this Mac runs the dashboard: it is hosted here or has no host yet.
    package func runsHere(_ id: String) -> Bool { hostedElsewhere(id) == nil }

    /// The text for a call that needs the host, or nil when this Mac is the host or can reach it.
    package func hostRefusal(_ id: String) -> String? {
        guard case .viewer(_, let name, let client) = placement(id) else { return nil }
        return client == nil ? Self.unreachable(name) : nil
    }

    /// "runs on <name>, not reachable", for a refused write and a tap.
    package nonisolated static func unreachable(_ name: String) -> String { RemoteDashboardView.notReachable(name) }

    /// What the Host picker offers for a dashboard: this Mac, then the Macs paired with it.
    package func hostChoices(for id: String) throws -> [HostChoice] {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        return HostChoice.choices(known: hosting.devices(), node: hosting.node(), current: dashboard.manifest.host)
    }

    /// Moves the dashboard to the Mac `node`: that Mac runs it from the next sync and this one stops. Nothing in the storage is copied.
    /// A host is this Mac or a Mac paired with it. `agent` nil is the user at the dashboard's menu.
    package func setHost(_ id: String, _ node: String, agent: AgentID? = nil) throws {
        guard store.dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        if let problem = AutomationValidator.hostProblem(node) { throw APIError.invalid(problem) }
        if let current = store.dashboard(id)?.manifest.host, current == node { return }
        if let refusal = HostChoice.refusal(node, in: HostChoice.choices(known: hosting.devices(), node: hosting.node(), current: nil)) {
            throw APIError.invalid(refusal)
        }
        try store.setHost(id, node, agent: agent)
        if !runsHere(id) { discardInstances(of: id) }
    }

    // MARK: Reading

    package func list() -> [RemoteDashboard] { store.dashboards.map(summary) }

    package func get(_ id: String) throws -> DashboardDetail {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        let data = (try? JSONSerialization.data(withJSONObject: store.data(id), options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let info = summary(dashboard)
        // The host decides what is approved, so a viewer lists what the host listed.
        let viewing = !runsHere(id)
        return DashboardDetail(dashboard: info, manifest: dashboard.manifest, script: dashboard.script, data: data,
                               problem: store.problems[id], undecided: viewing ? info.pendingTokens : store.undecided(id).sorted(),
                               decided: viewing ? info.decided : store.wasDecided(id))
    }

    /// Every dashboard's saved state, for the pet to answer from.
    package func allData() -> [DashboardData] {
        store.dashboards.map { dashboard in
            let data = (try? JSONSerialization.data(withJSONObject: store.data(dashboard.id), options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return DashboardData(id: dashboard.id, title: dashboard.manifest.title, data: data)
        }
    }

    package func data(_ id: String) throws -> DashboardData {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        return allData().first { $0.id == id } ?? DashboardData(id: id, title: dashboard.manifest.title, data: "{}")
    }

    /// The dashboard as the list shows it, for the answer to a decision.
    package func summary(_ id: String) throws -> RemoteDashboard {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        return summary(dashboard)
    }

    private func takesPasswords(_ dashboard: Dashboard) -> Bool { dashboard.script.contains("SecureField") }

    private func summary(_ dashboard: Dashboard) -> RemoteDashboard {
        let id = dashboard.id
        let manifest = dashboard.manifest
        let count = DashboardCount.value(showsCount: manifest.showsCountFlag, reported: counts[id], data: store.data(id))
        if let (_, name) = hostedElsewhere(id) {
            // Only the host's `approvals.json` counts. Until the host has answered, nothing is offered for a decision here.
            var info = RemoteDashboard(id: id, title: manifest.title, icon: manifest.icon, color: manifest.color, showsCount: manifest.showsCountFlag,
                                       count: count, capabilities: manifest.capabilities.rows(newTokens: [], takesPasswords: takesPasswords(dashboard)), host: manifest.host, hostName: name)
            if let theirs = hostSummaries[id] {
                info.approval = theirs.approval
                info.capabilities = theirs.capabilities
                info.pendingTokens = theirs.pendingTokens
                info.decided = theirs.decided
                info.count = manifest.showsCountFlag ? theirs.count ?? count : nil
            }
            return info
        }
        let undecided = store.undecided(id)
        return RemoteDashboard(id: id, title: manifest.title, icon: manifest.icon, color: manifest.color,
                               showsCount: manifest.showsCountFlag, count: count, approval: undecided.isEmpty ? "approved" : "pending",
                               capabilities: manifest.capabilities.rows(newTokens: store.wasDecided(id) ? undecided : [], takesPasswords: takesPasswords(dashboard)),
                               pendingTokens: undecided.sorted(), decided: store.wasDecided(id), host: manifest.host, hasDenied: store.hasDenied(id))
    }

    /// Where a dashboard's code is, for "Edit code" in the window. Nil when there is no such dashboard.
    package func scriptFile(_ id: String) -> URL? { store.dashboard(id) == nil ? nil : store.paths.script(id) }

    /// The image file `path` names inside the folder of dashboard `id`, or nil when it is outside that folder, is not an image or is too large.
    package func imageFile(_ id: String, path: String) -> URL? {
        store.dashboard(id) == nil ? nil : DashboardImages.resolve(path, in: store.paths.folder(id))
    }

    /// The number on the icon of the dashboard, or nil.
    package func count(_ id: String) -> Int? { store.dashboard(id).flatMap { summary($0).count } }

    // MARK: Writing

    /// `agent` is logged as the one that made the change, here and in `update` and `post`; nil is the user.
    @discardableResult
    package func create(_ request: CreateDashboardRequest, agent: AgentID? = .default) throws -> RemoteDashboard {
        var manifest = DashboardManifest(title: request.title, icon: request.icon ?? "square.grid.2x2", color: request.color ?? "blue",
                                         count: request.count ?? false, capabilities: request.capabilities ?? DashboardCapabilities())
        manifest.title = manifest.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // The dashboard runs on the Mac that creates it, unless the request names a paired Mac.
        if let host = request.host {
            if let refusal = HostChoice.refusal(host, in: HostChoice.choices(known: hosting.devices(), node: hosting.node(), current: nil)) {
                throw APIError.invalid(refusal)
            }
            manifest.host = host
        } else {
            manifest.host = hosting.node()
        }
        var id = request.id ?? DashboardValidator.slug(manifest.title)
        if request.id == nil {
            let base = id
            var n = 2
            while store.dashboard(id) != nil || FileManager.default.fileExists(atPath: store.paths.folder(id).path) {
                id = "\(String(base.prefix(36)))-\(n)"
                n += 1
            }
        }
        if let problem = DashboardRuntime.check(request.script) { throw APIError.invalid("the script does not work: \(problem)") }
        return summary(try store.create(id: id, manifest: manifest, script: request.script, agent: agent))
    }

    @discardableResult
    package func update(_ request: UpdateDashboardRequest, agent: AgentID? = .default) throws -> RemoteDashboard {
        guard let current = store.dashboard(request.id) else { throw APIError.notFound("no dashboard \(request.id)") }
        var manifest = current.manifest
        if let title = request.title { manifest.title = title.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let icon = request.icon { manifest.icon = icon }
        if let color = request.color { manifest.color = color }
        if let count = request.count { manifest.count = count }
        if let capabilities = request.capabilities { manifest.capabilities = capabilities }
        if let host = request.host, host != manifest.host {
            if let refusal = HostChoice.refusal(host, in: HostChoice.choices(known: hosting.devices(), node: hosting.node(), current: manifest.host)) {
                throw APIError.invalid(refusal)
            }
            manifest.host = host
        }
        if let script = request.script, let problem = DashboardRuntime.check(script) { throw APIError.invalid("the script does not work: \(problem)") }
        try store.update(request.id, manifest: manifest, script: request.script, agent: agent)
        return summary(store.dashboard(request.id) ?? current)
    }

    /// The user picked another name, icon or colour. Not a change to the code, so it never asks for approval, and the id, the
    /// storage and the approvals stay. `agent` nil, the default, is the user in the app; the CLI and the phone pass agent 1.
    package func setAppearance(id: String, title: String? = nil, icon: String? = nil, color: String? = nil, agent: AgentID? = nil) throws {
        guard let current = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        var manifest = current.manifest
        if let title {
            guard let cleaned = DashboardTitle.cleaned(title) else {
                throw APIError.invalid("title must be 1 to \(DashboardTitle.maxLength) characters")
            }
            manifest.title = cleaned
        }
        if let icon { manifest.icon = icon }
        if let color { manifest.color = color }
        try store.update(id, manifest: manifest, agent: agent)
    }

    /// `agent` is logged as the one that deleted it; nil is the user, from the dashboard's menu.
    package func delete(_ id: String, agent: AgentID? = .default) throws {
        try store.delete(id, agent: agent)
        lastLogged[id] = nil
        loggingNow[id] = nil
        counts[id] = nil
        hostSummaries[id] = nil
        stopWatching(id)
    }

    /// Whether `command` is covered by a `terminal` prefix the user approved for this dashboard, word by word. A dashboard that does
    /// not exist, or whose terminal capability waits for a decision, allows nothing.
    package func terminalAllowed(_ id: String, command: [String]) -> Bool {
        DashboardRuntime.terminalAllowed(command, by: store.allowed(id))
    }

    /// `tokens` is the list the caller showed the user. A list that is not the undecided one now is refused with a conflict.
    /// A dashboard another Mac runs refuses this: only the host's `approvals.json` counts. `approveHosted` sends the decision there.
    package func approve(_ id: String, tokens: Set<String>? = nil) throws {
        try requireHere(id)
        try store.approve(id, tokens: tokens)
    }

    package func deny(_ id: String, tokens: Set<String>? = nil) throws {
        try requireHere(id)
        try store.deny(id, tokens: tokens)
    }

    /// Puts the dashboard back to waiting for a decision. A dashboard another Mac runs refuses this, as it refuses a local decision.
    package func resetApproval(_ id: String) throws {
        try requireHere(id)
        try store.resetApproval(id)
    }

    /// The user approved the one command or host a click was refused for, from the banner. Other undecided capabilities stay undecided.
    package func allow(_ id: String, _ need: DashboardClickError.Need) throws {
        try requireHere(id)
        try store.allow(id, need)
    }

    /// Approves on the Mac that runs the dashboard: here when this Mac is the host, else a request to the host, which saves it in its own
    /// `approvals.json`. Nothing is saved here. The host's answer is kept so the sheet follows it.
    package func approveHosted(_ id: String, tokens: Set<String>? = nil) async throws {
        try await decideHosted(id, tokens: tokens, approving: true)
    }

    package func denyHosted(_ id: String, tokens: Set<String>? = nil) async throws {
        try await decideHosted(id, tokens: tokens, approving: false)
    }

    private func decideHosted(_ id: String, tokens: Set<String>?, approving: Bool) async throws {
        guard store.dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        guard case .viewer(_, let name, let client) = placement(id) else {
            if approving { try store.approve(id, tokens: tokens) } else { try store.deny(id, tokens: tokens) }
            return
        }
        guard let client else { throw APIError.unavailable(Self.unreachable(name)) }
        // A decision names the list the person saw, which is the host's list.
        let shown = (tokens ?? Set(hostSummaries[id]?.pendingTokens ?? [])).sorted()
        do {
            let updated = approving ? try await client.approveDashboard(id: id, tokens: shown) : try await client.denyDashboard(id: id, tokens: shown)
            hostSummaries[id] = updated
            changes.send()
            store.viewSignals.send(id)
        } catch ClientError.api(let status, _, let message) where status == 409 {
            throw APIError.conflict(message)
        } catch ClientError.api(_, _, let message) {
            throw APIError.failed(message)
        } catch {
            throw APIError.unavailable(Self.unreachable(name))
        }
    }

    private func requireHere(_ id: String) throws {
        guard let (_, name) = hostedElsewhere(id) else { return }
        throw APIError.unsupported("This dashboard runs on \(name). Decide there, or from a Mac that can reach it.")
    }

    /// Merges `data` into the storage of a dashboard. An automation or an agent posts through this. A dashboard that does not exist
    /// refuses the post, which is how a deleted dashboard's automations stop feeding it.
    @discardableResult
    package func post(_ request: DashboardPostRequest, agent: AgentID? = .default) throws -> DashboardData {
        guard store.dashboard(request.id) != nil else { throw APIError.notFound("no dashboard \(request.id)") }
        try requireWritable(request.id)
        guard let patch = (try? JSONSerialization.jsonObject(with: Data(request.data.utf8))) as? [String: Any] else {
            throw APIError.invalid("data must be a JSON object")
        }
        try store.merge(request.id, patch, agent: agent)
        return try data(request.id)
    }

    /// Posts an object from a script automation's `dashboard` action. `agent` is the automation's owner.
    package func post(id: String, patch: [String: Any], agent: AgentID? = .default) throws {
        guard store.dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        try requireWritable(id)
        try store.merge(id, patch, agent: agent)
    }

    /// A write to the saved data of a dashboard another Mac runs: this Mac never writes its own copy.
    private func requireWritable(_ id: String) throws {
        guard let (_, name) = hostedElsewhere(id) else { return }
        throw APIError.unavailable("Runs on \(name). The post goes to \(name), not this Mac.")
    }

    /// `post` for a caller that can wait: a dashboard hosted here is written here, and one hosted on another Mac is sent to that Mac,
    /// which writes it. It is refused with "Runs on <name>, not reachable" when that Mac cannot be reached. Nothing is queued.
    @discardableResult
    package func postHosted(_ request: DashboardPostRequest, agent: AgentID? = .default) async throws -> DashboardData {
        guard store.dashboard(request.id) != nil else { throw APIError.notFound("no dashboard \(request.id)") }
        guard case .viewer(_, let name, let client) = placement(request.id) else { return try post(request, agent: agent) }
        guard let patch = (try? JSONSerialization.jsonObject(with: Data(request.data.utf8))) as? [String: Any] else {
            throw APIError.invalid("data must be a JSON object")
        }
        try await sendPost(request.id, patch, to: client, name: name)
        return try data(request.id)
    }

    package func postHosted(id: String, patch: [String: Any], agent: AgentID? = .default) async throws {
        guard store.dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        guard case .viewer(_, let name, let client) = placement(id) else { return try post(id: id, patch: patch, agent: agent) }
        try await sendPost(id, patch, to: client, name: name)
    }

    private func sendPost(_ id: String, _ patch: [String: Any], to client: (any DashboardHostClient)?, name: String) async throws {
        guard let client else { throw APIError.unavailable(Self.unreachable(name)) }
        do { try await client.postDashboard(id: id, data: patch) } catch ClientError.api(_, _, let message) {
            throw APIError.failed(message)
        } catch {
            throw APIError.unavailable(Self.unreachable(name))
        }
    }

    // MARK: Running

    /// Runs the script and returns what it built. A script that fails gives the reason in `error`, not a thrown error.
    ///
    /// A dashboard another Mac runs is read from that Mac (`relay`), which opens it there: a viewer counts as open on the host. When
    /// that Mac cannot be reached, or `relay` is false, as for a phone's request to this Mac (no relaying through another Mac), the
    /// answer is the last view that Mac logged, with `notice` "Runs on <name>, not reachable".
    package func view(_ id: String, session: String = DashboardsAPI.macSession, relay: Bool = true) async throws -> RemoteDashboardView {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        if case .viewer(_, let name, let client) = placement(id) {
            discardInstances(of: id)
            return await hostedView(dashboard, name: name, client: relay ? client : nil, watch: session == Self.macSession && relay)
        }
        let info = summary(dashboard)
        if await usesClass(dashboard) { return await classView(dashboard, info: info, key: InstanceKey(id: id, session: session)) }
        do {
            let rendered = try await DashboardRuntime.render(script: dashboard.script, data: store.data(id), allowed: store.allowed(id), host: runtimeHost())
            if let reported = rendered.count, counts[id] != max(0, reported) { counts[id] = max(0, reported) }
            logView(id, rendered.root)
            return RemoteDashboardView(dashboard: summary(store.dashboard(id) ?? dashboard), root: rendered.root, updated: Date(),
                                       confirm: pendingConfirm(InstanceKey(id: id, session: session)))
        } catch {
            return RemoteDashboardView(dashboard: info, error: error.localizedDescription, updated: Date())
        }
    }

    /// The view of a dashboard another Mac runs: that Mac's, or its last logged view read-only.
    private func hostedView(_ dashboard: Dashboard, name: String, client: (any DashboardHostClient)?, watch: Bool) async -> RemoteDashboardView {
        let id = dashboard.id
        if let client {
            do {
                var live = try await client.dashboardView(id: id)
                hostSummaries[id] = live.dashboard
                live.dashboard = summary(store.dashboard(id) ?? dashboard)
                if watch { startWatching(id, view: live) }
                return live
            } catch ClientError.api(_, _, let message) {
                return RemoteDashboardView(dashboard: summary(dashboard), error: message, updated: Date())
            } catch {}
        }
        if watch { startWatching(id, view: nil) }
        let info = summary(dashboard)
        guard let saved = SyncFiles.shared?.savedView(id) else {
            return RemoteDashboardView(dashboard: info, error: "No saved view is available. Open this dashboard on \(name) to sync one.", updated: nil,
                                       notice: Self.unreachable(name))
        }
        return RemoteDashboardView(dashboard: info, root: saved.root, updated: saved.at, notice: Self.unreachable(name))
    }

    /// While the window has a hosted-elsewhere dashboard open, reads its view every `watchInterval` and tells the window when it differs
    /// from the last one it got, as the host's events do for a phone. The reads also keep the dashboard open on the host.
    private func startWatching(_ id: String, view: RemoteDashboardView?) {
        watched[id] = view
        guard watchers[id] == nil else { return }
        watchers[id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.watchInterval ?? .seconds(2))
                guard let self, !Task.isCancelled else { return }
                await self.pollHosted(id)
            }
        }
    }

    private func pollHosted(_ id: String) async {
        guard store.dashboard(id) != nil, case .viewer(_, _, let client) = placement(id) else { return stopWatching(id) }
        var next: RemoteDashboardView?
        if let client, let live = try? await client.dashboardView(id: id) {
            hostSummaries[id] = live.dashboard
            next = live
        }
        guard !Task.isCancelled, watchers[id] != nil else { return }
        let before = watched[id]
        watched[id] = next
        if before?.root != next?.root || before?.confirm != next?.confirm || before?.error != next?.error || before?.canGoBack != next?.canGoBack
            || (before == nil) != (next == nil) {
            changes.send()
            store.viewSignals.send(id)
            store.events?.publish(.dashboardsChanged, id: id)
        }
    }

    private func stopWatching(_ id: String) {
        watchers.removeValue(forKey: id)?.cancel()
        watched[id] = nil
    }

    /// Whether `error` says the Mac that runs a dashboard could not be reached, not that it answered with a refusal.
    private static func isUnreachable(_ error: Error) -> Bool {
        if case ClientError.api = error { return false }
        return true
    }

    /// The question the dashboard's script waits on in this session, without drawing the view again.
    package func pendingConfirm(_ id: String, session: String = DashboardsAPI.macSession) -> DashboardConfirm? {
        pendingConfirm(InstanceKey(id: id, session: session))
    }

    private func pendingConfirm(_ key: InstanceKey) -> DashboardConfirm? {
        (instances[key]?.pendingConfirm ?? clickGates[key]?.pending).map { DashboardConfirm(id: $0.id, text: $0.text) }
    }

    /// The person answered the question a script waits on. False when it is not the pending one any more, such as a second tap.
    @discardableResult
    package func answer(_ request: DashboardAnswerRequest, session: String = DashboardsAPI.macSession, relay: Bool = true) -> Bool {
        if case .viewer(_, _, let client) = placement(request.id) {
            // The script waits on the host, so the answer goes there.
            guard relay, let client else { return false }
            Task { _ = try? await client.dashboardAnswer(id: request.id, confirm: request.confirm, yes: request.yes) }
            return true
        }
        let key = InstanceKey(id: request.id, session: session)
        if let instance = instances[key], instance.answer(id: request.confirm, request.yes) { return true }
        return clickGates[key]?.answer(id: request.confirm, request.yes) ?? false
    }

    /// Runs the handler a view named. A data change and a prompt happen here. The rest comes back for the client to carry out.
    package func click(_ request: DashboardClickRequest, session: String = DashboardsAPI.macSession, relay: Bool = true) async throws -> RemoteDashboardClick {
        guard let dashboard = store.dashboard(request.id) else { throw APIError.notFound("no dashboard \(request.id)") }
        if let value = request.value, value.count > DashboardClickRequest.maxValueLength {
            return RemoteDashboardClick(error: "the text is longer than \(DashboardClickRequest.maxValueLength) characters")
        }
        if request.secret != nil, request.value != nil { return RemoteDashboardClick(error: "a click carries a text or a password, not both") }
        if let secret = request.secret, secret.count > DashboardSecrets.maxLength {
            return RemoteDashboardClick(error: "the password is longer than \(DashboardSecrets.maxLength) characters")
        }
        if case .viewer(_, let name, let client) = placement(request.id) {
            // The host runs the handler, renders again and logs the view. Nothing runs or is saved here.
            guard relay, let client else { return RemoteDashboardClick(error: Self.unreachable(name)) }
            do { return try await client.dashboardClick(id: request.id, handler: request.handler, value: request.value, secret: request.secret) } catch {
                return RemoteDashboardClick(error: Self.isUnreachable(error) ? Self.unreachable(name) : error.localizedDescription)
            }
        }
        let clicked: DashboardRuntime.Clicked
        let scope = DashboardSecrets.scope(id: request.id, session: session)
        // The text stays here. The script gets a handle id, and the handle leaves with the click, used or not.
        let handle = request.secret.map { secrets.mint($0, scope: scope) }
        defer { if let handle { _ = secrets.take(handle, scope: scope) } }
        do {
            if await usesClass(dashboard) {
                // A tap on a view of a closed instance has nothing to run: the next view starts the instance again.
                guard let instance = instances[InstanceKey(id: request.id, session: session)], !instance.isClosed else {
                    return RemoteDashboardClick(error: "this dashboard is not open")
                }
                // A handler may change state without `cx.notify()`, so a view kept from an earlier check is no longer current.
                fresh[InstanceKey(id: request.id, session: session)] = nil
                clicked = try await instance.click(handler: request.handler, value: request.value, secret: handle)
            } else {
                let key = InstanceKey(id: request.id, session: session)
                guard clickGates[key] == nil else { return RemoteDashboardClick(error: "answer the question this dashboard asked first") }
                let gate = ConfirmGate()
                gate.onChange { [weak self] in
                    Task { @MainActor in self?.confirmChanged(key) }
                }
                clickGates[key] = gate
                defer {
                    gate.close()
                    if clickGates[key] === gate { clickGates[key] = nil }
                }
                clicked = try await DashboardRuntime.click(script: dashboard.script, data: store.data(request.id), allowed: store.allowed(request.id),
                                                           host: runtimeHost(gate: gate, scope: scope), handler: request.handler, value: request.value, secret: handle)
            }
        } catch {
            return RemoteDashboardClick(error: error.localizedDescription)
        }
        var effects: [RemoteDashboardEffect] = []
        var problem: String?
        if !clicked.patch.isEmpty {
            // The user clicked, so the data change is the user's.
            do { try store.merge(request.id, clicked.patch, agent: nil) } catch { problem = error.localizedDescription }
        }
        for effect in clicked.effects {
            if effect.kind == "prompt", let text = effect.value {
                do { try await sources.prompt(text, request.id); effects.append(RemoteDashboardEffect(kind: "chat")) } catch { problem = error.localizedDescription }
            } else {
                effects.append(RemoteDashboardEffect(kind: effect.kind, value: effect.value))
            }
        }
        return RemoteDashboardClick(effects: effects, error: problem)
    }

    /// A back gesture: runs the class dashboard's `back(cx)`. An object-form dashboard, a class without `back` and a dashboard that is
    /// not open have nothing to run, and the call succeeds without doing anything.
    package func back(_ id: String, session: String = DashboardsAPI.macSession, relay: Bool = true) async throws -> RemoteDashboardClick {
        guard store.dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        if case .viewer(_, let name, let client) = placement(id) {
            guard relay, let client else { return RemoteDashboardClick(error: Self.unreachable(name)) }
            do { return try await client.dashboardBack(id: id) } catch {
                return RemoteDashboardClick(error: Self.isUnreachable(error) ? Self.unreachable(name) : error.localizedDescription)
            }
        }
        guard let instance = instances[InstanceKey(id: id, session: session)], !instance.isClosed else { return RemoteDashboardClick() }
        fresh[InstanceKey(id: id, session: session)] = nil
        do { try await instance.back() } catch { return RemoteDashboardClick(error: error.localizedDescription) }
        return RemoteDashboardClick()
    }

    // MARK: Screenshots

    nonisolated package static let screenshotPrefix = "screenshot-"
    /// Draws a tree to a PNG. The Mac attaches it; every other host leaves it nil and the tool answers that screenshots are not available.
    package var pictureRenderer: (@MainActor (DashboardPictureRequest) async throws -> DashboardPicture)?
    /// A screenshot of a class dashboard is taken once it has not asked to draw again for `screenshotQuiet` and no timer is overdue, or
    /// after `screenshotLimit`. A timer due later does not hold the picture.
    package var screenshotQuiet: Duration = .milliseconds(500)
    package var screenshotLimit: Duration = .seconds(3)

    /// What the dashboard draws, for a picture. It runs in its own session, so a window that has the dashboard open keeps its state, and
    /// the session closes before this returns. `dataOverlay` is merged over the saved data for this render only; nothing is saved and the
    /// synced view of the dashboard does not change. A script that fails throws its error text.
    package func snapshotView(_ id: String, dataOverlay: [String: Any]? = nil) async throws -> RemoteDashboardView {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        let session = Self.screenshotPrefix + UUID().uuidString
        if case .viewer = placement(id) {
            // The host's own view, or its last saved one with a notice. The overlay is not applied to another Mac's script.
            return try await view(id, session: session)
        }
        var merged = store.data(id)
        for (key, value) in dataOverlay ?? [:] {
            if value is NSNull { merged[key] = nil } else { merged[key] = value }
        }
        let info = summary(dashboard)
        if await usesClass(dashboard) {
            let key = InstanceKey(id: id, session: session)
            defer { discard(key) }
            let instance = try await instance(for: dashboard, key: key, data: merged)
            if let failure = instance.failure { throw APIError.invalid(failure) }
            var seen = instance.changeCount
            var rendered = try await instance.render(data: merged)
            let clock = ContinuousClock()
            let started = clock.now
            var lastChange = started
            while clock.now - started < screenshotLimit, instance.pendingConfirm == nil {
                try await Task.sleep(for: .milliseconds(25))
                if let failure = instance.failure { throw APIError.invalid(failure) }
                let count = instance.changeCount
                if count != seen {
                    seen = count
                    lastChange = clock.now
                    rendered = try await instance.render(data: merged)
                } else if clock.now - lastChange >= screenshotQuiet, !instance.hasOverdueTimer {
                    break
                }
            }
            return RemoteDashboardView(dashboard: info, root: rendered.root, updated: Date())
        }
        do {
            let rendered = try await DashboardRuntime.render(script: dashboard.script, data: merged, allowed: store.allowed(id), host: runtimeHost())
            return RemoteDashboardView(dashboard: info, root: rendered.root, updated: Date())
        } catch {
            throw APIError.invalid(error.localizedDescription)
        }
    }

    /// The picture `dashboards_screenshot` returns: a PNG, and the text that goes with it, which names the file it was saved to.
    package func screenshot(_ id: String, width: Double? = nil, height: Double? = nil, appearance: String? = nil,
                            dataOverlay: [String: Any]? = nil) async throws -> (data: Data, caption: String) {
        guard let renderer = pictureRenderer else { throw APIError.invalid("dashboard screenshots are not available on this host") }
        guard [nil, "light", "dark", "system"].contains(appearance) else { throw APIError.invalid("appearance is light, dark or system") }
        let shown = try await snapshotView(id, dataOverlay: dataOverlay)
        guard let root = shown.root else { throw APIError.invalid(shown.error ?? "the dashboard drew nothing") }
        let request = DashboardPictureRequest(id: id, title: shown.dashboard.title, root: root, width: min(max(width ?? 720, 320), 1600),
                                              height: height.map { min(max($0, 100), 4000) }, appearance: appearance ?? "system")
        let picture = try await renderer(request)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(id)-\(UUID().uuidString.prefix(8)).png")
        try picture.data.write(to: file)
        var caption = "\(shown.dashboard.title) (\(id)), \(request.appearance) appearance, \(picture.width) x \(picture.height) px at \(picture.scale)x. Saved to \(file.path)"
        if picture.scale == 1 { caption += ". It is drawn at 1x because 2x would be longer than 4096 px." }
        if let notice = shown.notice { caption += " Note: \(notice)." }
        if dataOverlay != nil, case .viewer = placement(id) { caption += " The data argument is ignored for a dashboard another Mac runs." }
        return (picture.data, caption)
    }

    // MARK: Class dashboards

    private func usesClass(_ dashboard: Dashboard) async -> Bool {
        if let known = classForm[dashboard.script] { return known }
        let result = await DashboardRuntime.isClass(dashboard.script)
        if classForm.count > 50 { classForm.removeAll() }
        classForm[dashboard.script] = result
        return result
    }

    private func classView(_ dashboard: Dashboard, info: RemoteDashboard, key: InstanceKey) async -> RemoteDashboardView {
        do {
            let instance = try await instance(for: dashboard, key: key)
            if let failure = instance.failure {
                // The failure is shown once. The next view starts the dashboard again.
                discard(key)
                return RemoteDashboardView(dashboard: info, error: failure, updated: Date())
            }
            if let question = instance.pendingConfirm {
                // The script waits for the answer and cannot draw, so the client gets the last view with the question.
                return RemoteDashboardView(dashboard: info, root: lastRoots[key], updated: Date(), confirm: DashboardConfirm(id: question.id, text: question.text))
            }
            let rendered: DashboardRuntime.Rendered
            if let kept = fresh.removeValue(forKey: key), kept.changeCount == instance.changeCount, kept.epoch == epoch, Date().timeIntervalSince(kept.at) < 2 {
                rendered = kept.rendered
            } else {
                let saved = store.snapshot(key.id)
                rendered = try await instance.render(data: saved.data, version: saved.version)
            }
            lastRoots[key] = rendered.root
            let confirm = instance.pendingConfirm.map { DashboardConfirm(id: $0.id, text: $0.text) }
            lastShown[key] = Shown(root: rendered.root, canGoBack: rendered.canGoBack, confirm: confirm)
            // Viewers show this view read-only when they cannot reach this Mac, as for an object-form dashboard.
            logView(key.id, rendered.root)
            return RemoteDashboardView(dashboard: summary(store.dashboard(key.id) ?? dashboard), root: rendered.root, updated: Date(),
                                       confirm: confirm, canGoBack: rendered.canGoBack ? true : nil)
        } catch {
            discard(key)
            return RemoteDashboardView(dashboard: info, error: error.localizedDescription, updated: Date())
        }
    }

    private func instance(for dashboard: Dashboard, key: InstanceKey, data override: [String: Any]? = nil) async throws -> DashboardInstance {
        let allowed = store.allowed(key.id)
        if let existing = instances[key] {
            if existing.script == dashboard.script, existing.allowed == allowed, !existing.isClosed { return existing }
            discard(key)
        }
        if let task = opening[key] { return try await task.value }
        let instance = DashboardInstance(script: dashboard.script, allowed: allowed, host: runtimeHost(scope: DashboardSecrets.scope(id: key.id, session: key.session)),
                                         stepDeadline: stepDeadline, minTimerMilliseconds: minTimerMilliseconds)
        instance.onChange { [weak self] in
            Task { @MainActor in self?.instanceChanged(key) }
        }
        let saved = store.snapshot(key.id)
        let data = override ?? saved.data
        let version = override == nil ? saved.version : nil
        let task = Task { @MainActor in
            try await instance.start(data: data, version: version)
            return instance
        }
        opening[key] = task
        closedWhileOpening.remove(key)
        defer { opening[key] = nil; closedWhileOpening.remove(key) }
        do {
            let started = try await task.value
            if closedWhileOpening.remove(key) != nil {
                started.close()
                throw DashboardInstance.Failed(message: "the dashboard was closed")
            }
            instances[key] = started
            return started
        } catch {
            instance.close()
            throw error
        }
    }

    /// `cx.notify()` ran, or the instance failed: every client that has this dashboard open asks for the view again.
    private func instanceChanged(_ key: InstanceKey) {
        guard instances[key] != nil else { return }
        // A screenshot's instance is nobody's window: it counts its own changes (`DashboardInstance.changeCount`), so nothing is sent.
        if key.session.hasPrefix(Self.screenshotPrefix) { return }
        // The script drew again. Clients are told only when the view they would get differs from the one they have.
        guard checking.insert(key).inserted else { recheck.insert(key); return }
        Task { @MainActor in
            repeat {
                recheck.remove(key)
                await publishIfViewChanged(key)
            } while recheck.contains(key)
            checking.remove(key)
        }
    }

    private func publishIfViewChanged(_ key: InstanceKey) async {
        guard let instance = instances[key] else { return }
        var shown: Shown?
        var rendered: DashboardRuntime.Rendered?
        if instance.failure == nil {
            if let question = instance.pendingConfirm {
                shown = Shown(root: lastRoots[key], canGoBack: lastShown[key]?.canGoBack ?? false, confirm: DashboardConfirm(id: question.id, text: question.text))
            } else {
                let at = epoch
                let count = instance.changeCount
                let saved = store.snapshot(key.id)
                if let drawn = try? await instance.render(data: saved.data, version: saved.version), instances[key] === instance {
                    rendered = drawn
                    shown = Shown(root: drawn.root, canGoBack: drawn.canGoBack, confirm: instance.pendingConfirm.map { DashboardConfirm(id: $0.id, text: $0.text) })
                    fresh[key] = Fresh(rendered: drawn, changeCount: count, epoch: at, at: Date())
                }
            }
        }
        guard instances[key] === instance else { return }
        // A failure, and a view that could not be drawn, are always news.
        if let shown, lastShown[key] == shown { return }
        if let shown {
            lastShown[key] = shown
            if let rendered { lastRoots[key] = rendered.root }
        }
        changes.send()
        store.viewSignals.send(key.id)
        store.events?.publish(.dashboardsChanged, id: key.id)
    }

    /// A question appeared for an object-form dashboard's click, or went away.
    private func confirmChanged(_ key: InstanceKey) {
        changes.send()
        store.viewSignals.send(key.id)
        store.events?.publish(.dashboardsChanged, id: key.id)
    }

    /// A dashboard this Mac no longer hosts must not keep a running instance: its timers would go on writing `storage.json` here.
    private func discardInstances(of id: String) {
        for key in Set(instances.keys).union(clickGates.keys) where key.id == id { discard(key) }
    }

    private func discard(_ key: InstanceKey) {
        if opening[key] != nil { closedWhileOpening.insert(key) }
        instances.removeValue(forKey: key)?.close()
        lastRoots[key] = nil
        lastShown[key] = nil
        fresh[key] = nil
        // A click waiting on a question resolves it false and finishes.
        clickGates[key]?.close()
        secrets.discard(scope: DashboardSecrets.scope(id: key.id, session: key.session))
    }

    /// The dashboard was closed in this session. Its instance stops, with its timers and async work.
    package func close(_ id: String, session: String = DashboardsAPI.macSession, relay: Bool = true) {
        if case .viewer(_, _, let client) = placement(id) {
            // The host stops the instance and its timers once no viewer has it open.
            discardInstances(of: id)
            stopWatching(id)
            if relay, let client { Task { try? await client.closeDashboard(id: id) } }
            return
        }
        discard(InstanceKey(id: id, session: session))
    }

    /// Stops every instance of a session, for a phone that went to the background or disconnected.
    package func closeAll(session: String) {
        for key in Set(instances.keys).union(clickGates.keys) where key.session == session { discard(key) }
    }

    /// How many instances are running. For tests.
    package var openInstances: Int { instances.count }

    // MARK: Counts

    /// What a dashboard may read changed. Every dashboard that is approved to read it draws again: the Mac's page and the phones ask for
    /// the view once more, and a class dashboard gets `render(ctx)` again. A change that leaves a count as it was still redraws.
    package func sourceChanged(_ name: String) {
        scheduleCounts()
        epoch += 1
        let readers = store.dashboards.filter { runsHere($0.id) && store.allowed($0.id).contains("read:\(name)") }
        if !readers.isEmpty { changes.send() }
        for dashboard in readers {
            store.viewSignals.send(dashboard.id)
            store.events?.publish(.dashboardsChanged, id: dashboard.id)
        }
    }

    /// Reads the number each counting dashboard reports. A script's `count` needs a run, so this works in the background and the
    /// icons pick the numbers up as they arrive. Many changes in a row cost one run.
    package func scheduleCounts() {
        countTask?.cancel()
        countTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.refreshCounts()
        }
    }

    package func refreshCounts() async {
        await refreshHostSummaries()
        for dashboard in store.dashboards where dashboard.manifest.showsCountFlag && runsHere(dashboard.id) {
            guard let rendered = try? await DashboardRuntime.render(script: dashboard.script, data: store.data(dashboard.id), allowed: store.allowed(dashboard.id),
                                                                    host: runtimeHost(), deadline: 10) else { continue }
            let value = rendered.count.map { max(0, $0) }
            if counts[dashboard.id] != value { counts[dashboard.id] = value }
            logView(dashboard.id, rendered.root)
        }
        for gone in counts.keys where store.dashboard(gone) == nil { counts[gone] = nil }
    }

    /// Writes the view to the change log for the Mac's own viewers, unless it is the tree written last. Encoding a large tree costs
    /// more than comparing it.
    private func logView(_ id: String, _ root: DashboardNode) {
        guard let log = SyncFiles.shared, lastLogged[id] != root, loggingNow[id] != root else { return }
        loggingNow[id] = root
        log.enqueueDashboardView(id, root: root) { [weak self] logged in
            Task { @MainActor in
                guard let self else { return }
                // A view enqueued after this one reports for itself.
                guard self.loggingNow[id] == root else { return }
                self.loggingNow[id] = nil
                if logged { self.lastLogged[id] = root }
            }
        }
    }

    /// Asks each Mac that runs a dashboard this Mac only views for its list: the numbers and approvals of those dashboards are the
    /// host's. This Mac runs none of their scripts.
    private func refreshHostSummaries() async {
        var byHost: [String: (client: any DashboardHostClient, ids: Set<String>)] = [:]
        for dashboard in store.dashboards {
            guard case .viewer(let node, _, let client) = placement(dashboard.id) else { continue }
            discardInstances(of: dashboard.id)
            guard let client else { continue }
            byHost[node, default: (client, [])].ids.insert(dashboard.id)
        }
        for (_, host) in byHost {
            guard let list = try? await host.client.dashboards() else { continue }
            var changed = false
            for summary in list where host.ids.contains(summary.id) && hostSummaries[summary.id] != summary {
                hostSummaries[summary.id] = summary
                counts[summary.id] = summary.count
                store.viewSignals.send(summary.id)
                changed = true
            }
            if changed { changes.send() }
        }
    }
}

extension DashboardManifest {
    /// `count` in the manifest, named for what it means at the call sites.
    package var showsCountFlag: Bool { count }
}

#if canImport(Combine)
extension DashboardsAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
