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
                 capabilities: DashboardCapabilities? = nil, script: String, by: String = "user") {
        self.id = id
        self.title = title
        self.icon = icon
        self.color = color
        self.count = count
        self.capabilities = capabilities
        self.script = script
        self.by = by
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
}

/// A nil field keeps its value.
package struct UpdateDashboardRequest: Codable, Equatable {
    package init(id: String, title: String? = nil, icon: String? = nil, color: String? = nil, count: Bool? = nil,
                 capabilities: DashboardCapabilities? = nil, script: String? = nil, by: String = "user") {
        self.id = id
        self.title = title
        self.icon = icon
        self.color = color
        self.count = count
        self.capabilities = capabilities
        self.script = script
        self.by = by
    }

    package var id: String
    package var title: String?
    package var icon: String?
    package var color: String?
    package var count: Bool?
    package var capabilities: DashboardCapabilities?
    package var script: String?
    package var by = "user"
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

package struct DashboardClickRequest: Codable, Equatable {
    package init(id: String, handler: String, value: String? = nil) {
        self.id = id
        self.handler = handler
        self.value = value
    }

    package var id: String
    package var handler: String
    /// The text of a `TextField` or `Search`, for the handler of a value event. Nil for a click.
    package var value: String?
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

/// A nil field keeps its value. The icon is an SF Symbol name and the colour one of `DashboardColors.names`.
package struct DashboardAppearanceRequest: Codable, Equatable {
    package init(id: String, icon: String? = nil, color: String? = nil) {
        self.id = id
        self.icon = icon
        self.color = color
    }

    package var id: String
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
    package var sources: Sources
    /// The host a script gets. Tests replace it.
    package var host: DashboardRuntime.Host?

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
    /// The time limit for each step of an instance, and the shortest timer. Tests shorten them.
    package var stepDeadline = DashboardRuntime.stepDeadline
    package var minTimerMilliseconds = DashboardRuntime.minTimerMilliseconds

    package init(store: DashboardStore, sources: Sources = Sources()) {
        self.store = store
        self.sources = sources
        forwarding = [store.changes.observe { [weak self] in
            self?.changes.send()
            self?.scheduleCounts()
        }]
        scheduleCounts()
    }

    private func runtimeHost(gate: ConfirmGate? = nil) -> DashboardRuntime.Host {
        var made = baseHost()
        if let gate { made.confirm = { gate.ask($0) } }
        return made
    }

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

    // MARK: Reading

    package func list() -> [RemoteDashboard] { store.dashboards.map(summary) }

    package func get(_ id: String) throws -> DashboardDetail {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        let data = (try? JSONSerialization.data(withJSONObject: store.data(id), options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return DashboardDetail(dashboard: summary(dashboard), manifest: dashboard.manifest, script: dashboard.script, data: data,
                               problem: store.problems[id], undecided: store.undecided(id).sorted(), decided: store.wasDecided(id))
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

    private func summary(_ dashboard: Dashboard) -> RemoteDashboard {
        let id = dashboard.id
        let undecided = store.undecided(id)
        let count = DashboardCount.value(showsCount: dashboard.manifest.showsCountFlag, reported: counts[id], data: store.data(id))
        return RemoteDashboard(id: id, title: dashboard.manifest.title, icon: dashboard.manifest.icon, color: dashboard.manifest.color,
                               showsCount: dashboard.manifest.showsCountFlag, count: count, approval: undecided.isEmpty ? "approved" : "pending",
                               capabilities: dashboard.manifest.capabilities.rows(newTokens: store.wasDecided(id) ? undecided : []),
                               pendingTokens: undecided.sorted(), decided: store.wasDecided(id))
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
        if let script = request.script, let problem = DashboardRuntime.check(script) { throw APIError.invalid("the script does not work: \(problem)") }
        try store.update(request.id, manifest: manifest, script: request.script, agent: agent)
        return summary(store.dashboard(request.id) ?? current)
    }

    /// The user picked another icon or colour. Not a change to the code, so it never asks for approval. `agent` nil, the default, is
    /// the user in the app; the CLI and the phone pass agent 1.
    package func setAppearance(id: String, icon: String?, color: String?, agent: AgentID? = nil) throws {
        guard let current = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        var manifest = current.manifest
        if let icon { manifest.icon = icon }
        if let color { manifest.color = color }
        try store.update(id, manifest: manifest, agent: agent)
    }

    /// `agent` is logged as the one that deleted it; nil is the user, from the dashboard's menu.
    package func delete(_ id: String, agent: AgentID? = .default) throws {
        try store.delete(id, agent: agent)
        counts[id] = nil
    }

    /// Whether `command` is covered by a `terminal` prefix the user approved for this dashboard, word by word. A dashboard that does
    /// not exist, or whose terminal capability waits for a decision, allows nothing.
    package func terminalAllowed(_ id: String, command: [String]) -> Bool {
        DashboardRuntime.terminalAllowed(command, by: store.allowed(id))
    }

    /// `tokens` is the list the caller showed the user. A list that is not the undecided one now is refused with a conflict.
    package func approve(_ id: String, tokens: Set<String>? = nil) throws { try store.approve(id, tokens: tokens) }

    package func deny(_ id: String, tokens: Set<String>? = nil) throws { try store.deny(id, tokens: tokens) }

    /// The user approved the one command or host a click was refused for, from the banner. Other undecided capabilities stay undecided.
    package func allow(_ id: String, _ need: DashboardClickError.Need) throws { try store.allow(id, need) }

    /// Merges `data` into the storage of a dashboard. An automation or an agent posts through this. A dashboard that does not exist
    /// refuses the post, which is how a deleted dashboard's automations stop feeding it.
    @discardableResult
    package func post(_ request: DashboardPostRequest, agent: AgentID? = .default) throws -> DashboardData {
        guard store.dashboard(request.id) != nil else { throw APIError.notFound("no dashboard \(request.id)") }
        guard let patch = (try? JSONSerialization.jsonObject(with: Data(request.data.utf8))) as? [String: Any] else {
            throw APIError.invalid("data must be a JSON object")
        }
        try store.merge(request.id, patch, agent: agent)
        return try data(request.id)
    }

    /// Posts an object from a script automation's `dashboard` action. `agent` is the automation's owner.
    package func post(id: String, patch: [String: Any], agent: AgentID? = .default) throws {
        guard store.dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        try store.merge(id, patch, agent: agent)
    }

    // MARK: Running

    /// Runs the script and returns what it built. A script that fails gives the reason in `error`, not a thrown error.
    package func view(_ id: String, session: String = DashboardsAPI.macSession) async throws -> RemoteDashboardView {
        guard let dashboard = store.dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        let info = summary(dashboard)
        if await usesClass(dashboard) { return await classView(dashboard, info: info, key: InstanceKey(id: id, session: session)) }
        do {
            let rendered = try await DashboardRuntime.render(script: dashboard.script, data: store.data(id), allowed: store.allowed(id), host: runtimeHost())
            if let reported = rendered.count, counts[id] != max(0, reported) { counts[id] = max(0, reported) }
            SyncFiles.shared?.dashboardView(id, root: rendered.root)
            return RemoteDashboardView(dashboard: summary(store.dashboard(id) ?? dashboard), root: rendered.root, updated: Date(),
                                       confirm: pendingConfirm(InstanceKey(id: id, session: session)))
        } catch {
            return RemoteDashboardView(dashboard: info, error: error.localizedDescription, updated: Date())
        }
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
    package func answer(_ request: DashboardAnswerRequest, session: String = DashboardsAPI.macSession) -> Bool {
        let key = InstanceKey(id: request.id, session: session)
        if let instance = instances[key], instance.answer(id: request.confirm, request.yes) { return true }
        return clickGates[key]?.answer(id: request.confirm, request.yes) ?? false
    }

    /// Runs the handler a view named. A data change and a prompt happen here. The rest comes back for the client to carry out.
    package func click(_ request: DashboardClickRequest, session: String = DashboardsAPI.macSession) async throws -> RemoteDashboardClick {
        guard let dashboard = store.dashboard(request.id) else { throw APIError.notFound("no dashboard \(request.id)") }
        if let value = request.value, value.count > DashboardClickRequest.maxValueLength {
            return RemoteDashboardClick(error: "the text is longer than \(DashboardClickRequest.maxValueLength) characters")
        }
        let clicked: DashboardRuntime.Clicked
        do {
            if await usesClass(dashboard) {
                // A tap on a view of a closed instance has nothing to run: the next view starts the instance again.
                guard let instance = instances[InstanceKey(id: request.id, session: session)], !instance.isClosed else {
                    return RemoteDashboardClick(error: "this dashboard is not open")
                }
                clicked = try await instance.click(handler: request.handler, value: request.value)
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
                                                           host: runtimeHost(gate: gate), handler: request.handler, value: request.value)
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
    package func back(_ id: String, session: String = DashboardsAPI.macSession) async throws -> RemoteDashboardClick {
        guard store.dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        guard let instance = instances[InstanceKey(id: id, session: session)], !instance.isClosed else { return RemoteDashboardClick() }
        do { try await instance.back() } catch { return RemoteDashboardClick(error: error.localizedDescription) }
        return RemoteDashboardClick()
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
            let rendered = try await instance.render(data: store.data(key.id))
            lastRoots[key] = rendered.root
            return RemoteDashboardView(dashboard: summary(store.dashboard(key.id) ?? dashboard), root: rendered.root, updated: Date(),
                                       confirm: instance.pendingConfirm.map { DashboardConfirm(id: $0.id, text: $0.text) },
                                       canGoBack: rendered.canGoBack ? true : nil)
        } catch {
            discard(key)
            return RemoteDashboardView(dashboard: info, error: error.localizedDescription, updated: Date())
        }
    }

    private func instance(for dashboard: Dashboard, key: InstanceKey) async throws -> DashboardInstance {
        let allowed = store.allowed(key.id)
        if let existing = instances[key] {
            if existing.script == dashboard.script, existing.allowed == allowed, !existing.isClosed { return existing }
            discard(key)
        }
        if let task = opening[key] { return try await task.value }
        let instance = DashboardInstance(script: dashboard.script, allowed: allowed, host: runtimeHost(),
                                         stepDeadline: stepDeadline, minTimerMilliseconds: minTimerMilliseconds)
        instance.onChange { [weak self] in
            Task { @MainActor in self?.instanceChanged(key) }
        }
        let data = store.data(key.id)
        let task = Task { @MainActor in
            try await instance.start(data: data)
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
        changes.send()
        store.events?.publish(.dashboardsChanged, id: key.id)
    }

    /// A question appeared for an object-form dashboard's click, or went away.
    private func confirmChanged(_ key: InstanceKey) {
        changes.send()
        store.events?.publish(.dashboardsChanged, id: key.id)
    }

    private func discard(_ key: InstanceKey) {
        if opening[key] != nil { closedWhileOpening.insert(key) }
        instances.removeValue(forKey: key)?.close()
        lastRoots[key] = nil
        // A click waiting on a question resolves it false and finishes.
        clickGates[key]?.close()
    }

    /// The dashboard was closed in this session. Its instance stops, with its timers and async work.
    package func close(_ id: String, session: String = DashboardsAPI.macSession) {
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
        let readers = store.dashboards.filter { store.allowed($0.id).contains("read:\(name)") }
        if !readers.isEmpty { changes.send() }
        for dashboard in readers { store.events?.publish(.dashboardsChanged, id: dashboard.id) }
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
        for dashboard in store.dashboards where dashboard.manifest.showsCountFlag {
            guard let rendered = try? await DashboardRuntime.render(script: dashboard.script, data: store.data(dashboard.id), allowed: store.allowed(dashboard.id),
                                                                    host: runtimeHost(), deadline: 10) else { continue }
            let value = rendered.count.map { max(0, $0) }
            if counts[dashboard.id] != value { counts[dashboard.id] = value }
            SyncFiles.shared?.dashboardView(dashboard.id, root: rendered.root)
        }
        for gone in counts.keys where store.dashboard(gone) == nil { counts[gone] = nil }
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
