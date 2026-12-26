import Foundation
import IronPetKit
import Observation

/// The dashboards the Mac has, for the top of the More tab. The Mac runs each script; this model only lists them and follows
/// `dashboards.changed`, so an icon, a title or a count changed on the Mac shows here without a pull.
@MainActor @Observable
final class DashboardsModel: SocketModel {
    private(set) var dashboards: [RemoteDashboard] = []

    /// The dashboards the phone synced. `localOnly` reads them for the phone's tabs. The "Mac did not answer" fallback to them stays until the demo moves onto the local database; the demo is never offline.
    @ObservationIgnored var local: LocalDashboards?
    /// True while the list comes from the phone's copy. A Mac that answers again turns it off.
    private(set) var showsLocal = false
    /// The phone's tabs read only the synced copy: the list never asks a Mac.
    @ObservationIgnored var localOnly = false

    /// What the dashboards add to the More tab's badge: the counts they show.
    var badge: Int { dashboards.compactMap(\.count).reduce(0, +) }

    /// Dashboards that wait for a decision. The More tab's badge counts them as well, like the automations that wait for Approve.
    var waitingForApproval: [RemoteDashboard] { dashboards.filter { $0.approval == "pending" } }

    /// What the last Approve or Deny said went wrong, in the Mac's words. A conflict means the request changed after it was shown.
    private(set) var decisionNotice: String?

    /// The client of the Mac that runs a dashboard, when that is not the Mac this list talks to. An Approve or Deny goes there and is
    /// saved there: only the host's approvals count. Nil keeps the list's own client.
    @ObservationIgnored var hostClient: (RemoteDashboard) -> IronPetClient? = { _ in nil }

    override func reload() async {
        if localOnly, let local {
            dashboards = (try? local.list()) ?? []
            showsLocal = true
            loaded = true
            return
        }
        // A Mac that is older than this phone has no dashboards route. The list is empty for it, not a failed read.
        let list = await read { () async throws -> [RemoteDashboard] in
            do { return try await self.client.dashboards() } catch ClientError.api(_, _, _), ClientError.invalidResponse { return [] }
        }
        if let list {
            showsLocal = false
            dashboards = list
        } else if let local, lastError.map(RequestRetry.isTransient) ?? false {
            // The Mac did not answer. The list is what the phone synced, until it does.
            dashboards = (try? local.list()) ?? []
            showsLocal = true
            loaded = true
        }
    }

    override func handle(_ event: RemoteEvent) async {
        if event.kind == RemoteEvent.dashboardsChanged { debouncer.run("dashboards") { [weak self] in await self?.reload() } }
    }

    /// Approves exactly what the dashboard showed. The Mac refuses a list that is no longer the pending one, and the phone then shows the new one.
    func approve(_ dashboard: RemoteDashboard) async {
        let target = hostClient(dashboard) ?? client
        await decide(dashboard) { try await target.approveDashboard(id: dashboard.id, tokens: dashboard.pendingTokens) }
    }

    func deny(_ dashboard: RemoteDashboard) async {
        let target = hostClient(dashboard) ?? client
        await decide(dashboard) { try await target.denyDashboard(id: dashboard.id, tokens: dashboard.pendingTokens) }
    }

    private func decide(_ dashboard: RemoteDashboard, _ call: @escaping () async throws -> RemoteDashboard) async {
        decisionNotice = nil
        // A decision is the host's, and cannot sync. With the host away nothing is sent and nothing changes.
        guard !showsLocal || hostClient(dashboard) != nil else { decisionNotice = NeedsMac.message; return }
        var conflict = false
        let result = await run { () async throws -> RemoteDashboard? in
            do { return try await call() } catch ClientError.api(let status, _, _) where status == 409 { conflict = true; return nil }
        }
        if let updated = result ?? nil, let index = dashboards.firstIndex(where: { $0.id == updated.id }) {
            dashboards[index] = updated
        } else {
            if conflict { decisionNotice = "This request changed on the Mac. Look at it again before you decide." }
            await reload()
        }
    }

    /// Changes the name, the icon or the colour. The Mac applies it and every client follows. True when the Mac took it.
    @discardableResult
    func setAppearance(_ dashboard: RemoteDashboard, title: String? = nil, icon: String? = nil, color: String? = nil) async -> Bool {
        guard !showsLocal else { decisionNotice = NeedsMac.message; return false }
        guard let updated = await run({ try await self.client.setDashboardAppearance(id: dashboard.id, title: title, icon: icon, color: color) }) else { return false }
        if let index = dashboards.firstIndex(where: { $0.id == updated.id }) { dashboards[index] = updated }
        return true
    }
}

/// One dashboard open on the phone: the view the Mac built, and what a tap does.
@MainActor @Observable
final class DashboardViewModel: SocketModel {
    let id: String
    private(set) var view: RemoteDashboardView?
    /// The phone's copy of the dashboards. When the Mac does not answer, the last view it rendered shows from here, read-only.
    @ObservationIgnored var local: LocalDashboards?
    /// True while `view` is the phone's copy of the Mac's last view. Taps do nothing then.
    private(set) var showsLocal = false
    /// The phone's tabs read only the synced copy: the view never asks a Mac.
    @ObservationIgnored var localOnly = false
    /// The name of the Mac that runs this dashboard, for "Runs on <name>, not reachable". Nil when the phone does not know it.
    @ObservationIgnored var hostName: String?
    /// What the last tap said went wrong, in the Mac's words.
    var notice: String?
    /// The chat tab opens when a tap sent the pet a prompt.
    @ObservationIgnored var openChat: () -> Void = {}
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }

    init(id: String, client: IronPetClient, events: any EventSignalSource, network: NetworkHealth? = nil, onUnauthorized: @escaping () -> Void) {
        self.id = id
        super.init(client: client, events: events, network: network, onUnauthorized: onUnauthorized)
    }

    override func reload() async {
        if localOnly {
            view = local.flatMap { try? $0.view(id) }
            showsLocal = true
            loaded = true
            return
        }
        if let current = await read({ try await self.client.dashboardView(id: self.id) }) {
            showsLocal = false
            view = current
        } else if let local, lastError.map(RequestRetry.isTransient) ?? false, let saved = try? local.view(id) {
            view = saved
            showsLocal = true
            loaded = true
        }
    }

    /// The screen closed or the app went to the background: the Mac stops this dashboard's instance and its timers. `start()` opens it again.
    override func stop() {
        super.stop()
        guard !localOnly else { return }
        let client = client, id = id
        Task { try? await client.closeDashboard(id: id) }
    }

    override func handle(_ event: RemoteEvent) async {
        // The id is the dashboard that changed. An event with no id reads every dashboard again.
        // While a tap or a back gesture runs, it reads the view itself when the Mac has answered, so the event it caused reads nothing more.
        if event.kind == RemoteEvent.dashboardsChanged, event.id == nil || event.id == id, reloadsItself == 0 {
            debouncer.run("dashboard-\(id)") { [weak self] in await self?.reload() }
        }
    }

    /// Above zero from a tap's or a back gesture's request until its own reload ends. `handle` ignores `dashboards.changed` then.
    @ObservationIgnored private var reloadsItself = 0

    /// The Mac gets the texts of the fields one at a time, in the order they were typed.
    @ObservationIgnored let values = DashboardValueQueue()

    /// The person answered the question the script waits on. The Mac carries on and tells this screen what changed.
    func answer(_ question: DashboardConfirm, yes: Bool) async {
        guard hostNotice == nil else { return }
        view?.confirm = nil
        _ = await run({ try await self.client.dashboardAnswer(id: self.id, confirm: question.id, yes: yes) })
    }

    /// "Runs on <name>, not reachable" while the view is a saved copy of a dashboard whose host the phone knows, or the Mac that
    /// answered said so itself (`RemoteDashboardView.notice`). Taps do nothing then and nothing is queued.
    var hostNotice: String? {
        if let notice = view?.notice { return notice }
        guard showsLocal else { return nil }
        return (hostName ?? view?.dashboard.hostName).map(RemoteDashboardView.notReachable)
    }

    /// True while the Mac's script can go back, so the screen's back gestures call `back()` instead of leaving. Never from the phone's copy.
    var canGoBack: Bool { view?.canGoBack == true && !showsLocal && view?.notice == nil }

    /// The back button or the edge swipe on a dashboard that can go back: the Mac runs the script's `back(cx)` and the screen draws the list again.
    func back() async {
        guard canGoBack else { return }
        reloadsItself += 1
        defer { reloadsItself -= 1 }
        guard let result = await run({ try await self.client.dashboardBack(id: self.id) }) else { return }
        notice = result.error
        await reload()
        debouncer.cancel("dashboard-\(id)")
    }

    /// The send of a queued field event. A password goes as `secret` and never as `value`.
    func tap(_ event: DashboardValueEvent) async {
        await tap(event.action, value: event.isSecret ? nil : event.value, secret: event.isSecret ? event.value : nil)
    }

    func tap(_ handler: String, value: String? = nil, secret: String? = nil) async {
        // The copy of a view has no Mac behind it. A tap sends no request, changes nothing and says it needs the Mac.
        guard hostNotice == nil else { return }
        guard !showsLocal else { notice = NeedsMac.message; return }
        reloadsItself += 1
        defer { reloadsItself -= 1 }
        guard let result = await run({ try await self.client.dashboardClick(id: self.id, handler: handler, value: value, secret: secret) }) else { return }
        notice = result.error
        for effect in result.effects {
            switch effect.kind {
            case "chat": openChat()
            case "open": if let text = effect.value, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()) { openLink(url) }
            default: break // A file is on the Mac.
            }
        }
        await reload()
        debouncer.cancel("dashboard-\(id)")
    }
}
