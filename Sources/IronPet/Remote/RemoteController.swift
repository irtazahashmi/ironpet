import Foundation
import IronPetCore
import IronPetServer
import struct IronPetKit.PairingLink
import struct IronPetKit.ServerEndpoint
import IronPetMacServer
import SwiftUI
import IronPetRemoteNetwork

/// Runs the remote API for the Mac app: starts and stops the server when the settings change, shows the pairing bubble, and holds what the
/// Devices page shows. The server and service know nothing about the app, and this class is the only place that connects them.
@MainActor
final class RemoteController: ObservableObject {
    enum Status: Equatable {
        case off
        case listening(port: Int)
        case failed(String)
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var devices: [RemoteDevice] = []
    /// The rows of "Devices paired with <Mac>": the devices that paired to this Mac, then the Macs this Mac paired to, with their status.
    @Published private(set) var rows: [PairedDeviceRow] = []
    /// When `rows` were read, for the status lines.
    @Published private(set) var rowsRead = Date()
    /// A token of a Mac this Mac paired to needs the user's Keychain answer, so its loop waits for Allow Keychain access.
    @Published private(set) var keychainAccessNeeded = false
    /// The Macs the job host picker lists, this one first. Empty until the app has attached the job host.
    @Published private(set) var jobHostChoices: [JobHostChoice] = []
    /// Set when the computer chosen as the job host is gone: says which computer runs the jobs now.
    @Published private(set) var jobHostStaleNote: String?
    /// The code on screen. It goes away when it is used, expires or five wrong codes close the pairing screen.
    @Published private(set) var pairing: RemotePairingCode?
    @Published private(set) var pairingNote: String?
    /// The lines of the Network picker. `refreshAddresses` re-reads them.
    @Published private(set) var addresses: [NetworkAddress] = []

    let service: RemoteService
    /// The job host the page shows and changes: the app's, or the screenshot renderer's own.
    private var jobHost: JobHostAPI? { previewJobHost ?? api?.jobHost }
    private var previewJobHost: JobHostAPI?
    /// Nil for the screenshot renderer, which shows the page without a server.
    let server: RemoteServer?
    private let settings: SettingsAPI
    /// Where a phone's agent is dropped when its device is revoked. Nil for the screenshot renderer.
    private weak var agentRecords: AgentRecordsAPI?
    /// Owns the sync loops to the Macs this Mac pairs to. Nil for the screenshot renderer.
    private weak var api: IronPetAPI?
    private var syncClients: SyncClients? { api?.syncClients }
    private let bubbles: BubbleStore
    private let chime: () -> Void
    private var running: Task<Void, Never>?
    private var again = false
    private var settingsWatch: APIEventBus.Subscription?
    private var expiry: Task<Void, Never>?
    /// True while the Devices page is open. A code is only made, and made again after it expires, while someone can see it.
    private var pageOpen = false
    /// Reads the rows again while the Devices page is open, so a status changes without reopening it.
    private var statusTicker: Task<Void, Never>?
    /// Announces the listener on the network while it serves HTTPS, so a phone can find this Mac (issue 704).
    private let bonjour = BonjourAdvertiser()
    /// How often the open Devices page reads the status again. A peer that stops answering shows as unreachable within the two
    /// minutes of decision 5 plus this.
    static let statusRefresh: Duration = .seconds(15)
    private let interfaces: () -> [InterfaceAddress]
    private let tailscale: () async -> TailscaleStatus?
    private var tailscaleStatus: TailscaleStatus?
    private let transport: RemoteTransport
    private let network: NetworkWatching?
    private let timing: Timing
    /// True while a `tailscale status` read runs, so a trigger or the retry never starts a second one.
    private var reading = false
    /// A trigger came in during a read: read once more when it ends.
    private var readQueued = false
    private var debounce: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    /// When the current run of failed or waiting checks began. The retry slows down two minutes after it.
    private var retrySince = ContinuousClock.now
    /// The last start on a bind address failed, so the retry tries again.
    private var bindFailed = false

    /// How long the controller waits between looks at the network. Tests pass milliseconds.
    struct Timing {
        /// Triggers closer together than this make one read.
        var debounce: Duration = .seconds(1)
        /// The wait between retries while the address is not usable.
        var retry: Duration = .seconds(5)
        /// The wait after `slowAfter` of retries without success.
        var slowRetry: Duration = .seconds(60)
        var slowAfter: Duration = .seconds(120)
    }

    /// A controller for `--render-previews`: a page over sample devices and sample addresses, with no server and no app.
    init(preview service: RemoteService, settings: SettingsAPI, bubbles: BubbleStore, status: Status, interfaces sample: [InterfaceAddress],
         jobHost: JobHostAPI? = nil) {
        previewJobHost = jobHost
        self.settings = settings
        self.bubbles = bubbles
        chime = {}
        self.service = service
        server = nil
        self.status = status
        interfaces = { sample }
        tailscale = { nil }
        transport = MacRemoteTransport.transport
        network = nil
        timing = Timing()
        addresses = RemoteNetwork.addresses(from: sample)
        isPreview = true
        refreshDevices()
    }

    init(api: IronPetAPI, settings: SettingsAPI, database: Database, bubbles: BubbleStore, chime: @escaping () -> Void = {}, activity: ActivityLog?,
         storage: RemoteKeyStorage = FileKeyStorage(), now: @escaping () -> Date = Date.init,
         interfaces: @escaping () -> [InterfaceAddress] = RemoteNetwork.interfaces, tailscale: @escaping () async -> TailscaleStatus? = RemoteNetwork.readTailscale,
         uploads: RemoteUploads? = nil, transport: RemoteTransport = MacRemoteTransport.transport,
         network: NetworkWatching? = nil, timing: Timing = Timing()) {
        self.transport = transport
        let network = network ?? MacNetworkWatcher()
        self.network = network
        self.timing = timing
        self.settings = settings
        agentRecords = api.agentRecords
        self.api = api
        self.interfaces = interfaces
        self.tailscale = tailscale
        self.bubbles = bubbles
        self.chime = chime
        service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: storage), now: now)
        server = RemoteServer(api: api, service: service, transport: transport, terminal: MacTerminalProcess.spawn, uploads: uploads)
        watchSyncClients()
        refreshDevices()
        addresses = RemoteNetwork.addresses(from: interfaces())
        service.activity = { event in activity?.record(event) }
        // The name the user gave the Mac in System Settings, which a paired device shows for it.
        service.hostName = { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }
        service.onPairingRequest = { [weak self] request in
            Task { @MainActor in self?.showPairing(request) }
        }
        service.onDevicePaired = { [weak self] device, local in
            Task { @MainActor in self?.showPaired(device, local: local) }
        }
        service.onPairingResolved = { [weak self] id in
            Task { @MainActor in self?.bubbles.dismiss(Announcer.remotePairingID(id)) }
        }
        service.onPairingClosed = { [weak self] in
            Task { @MainActor in
                self?.pairing = nil
                self?.pairingNote = "Five wrong codes were sent, so the pairing code is closed. Make a new one."
            }
        }
        service.onIdentityRotated = { [weak self] in
            Task { @MainActor in
                guard let self, self.server?.servedFingerprint != nil else { return }
                self.pairing = nil
                self.reconcile()
            }
        }
        service.onAuthBurst = { [weak self] in
            Task { @MainActor in if let self { self.bubbles.show(Announcer.remoteBlockedBubble()) } }
        }
        service.onDevicesChanged = { [weak self] in
            Task { @MainActor in self?.refreshDevices() }
        }
        // A change of `remote.enabled` or `remote.port`, from the Devices page, a hand edit of config.json or the settings API.
        settingsWatch = api.events.subscribe { [weak self] event in
            if event.kind == .settingsChanged { self?.reconcile() }
        }
        // Tailscale and the network often come up after the app at login, and the address can change after a wake.
        network.start { [weak self] in self?.networkChanged() }
        refreshAddresses()
    }

    // MARK: Server

    /// Makes the server match the settings: listening on the port when the API is on, closed when it is off. Safe to call often.
    func reconcile() {
        if running != nil {
            again = true
            return
        }
        running = Task {
            repeat {
                again = false
                await match()
            } while again
            running = nil
            updateRetry()
        }
    }

    /// Returns when the server matches the settings. Tests wait on it after changing a setting.
    func settled() async {
        while let running { await running.value }
    }

    private func match() async {
        guard let server else { return }
        while true {
            let want = settings.config.remote
            let bind = want.enabled ? endpoint.bindIP : nil
            if want.enabled { service.identity.ensure() }
            let served = bind == nil ? nil : service.identity.fingerprint
            if server.isRunning, !want.enabled || server.port != want.port || server.secureAddress != bind || server.servedFingerprint != served {
                await server.stop()
                bonjour.stop()
                status = .off
                pairing = nil
            } else if want.enabled, !server.isRunning {
                do {
                    try await server.start(port: want.port, secureAddress: bind)
                    bindFailed = false
                    status = .listening(port: server.port ?? want.port)
                    // Only the listener on the network is announced. A plain loopback listener is nobody else's to find.
                    bonjour.update(name: machineName, port: bind == nil ? nil : server.port ?? want.port)
                    ensurePairing()
                } catch {
                    let place = bind.map { "\($0):\(want.port)" } ?? "127.0.0.1:\(want.port)"
                    status = .failed("Could not listen on \(place): \(error.localizedDescription)")
                    bindFailed = bind != nil
                    return
                }
            } else {
                // Switching off after a failed start must not leave the failure on the page.
                if !want.enabled { status = .off; bonjour.stop(); bindFailed = false }
                return
            }
        }
    }

    // MARK: Network

    /// Where the phone connects, from the saved address and the interfaces read last.
    var endpoint: RemoteEndpoint { RemoteNetwork.endpoint(setting: settings.config.remote.address, addresses: addresses) }

    /// Re-reads the Mac's interfaces and the Tailscale name, then moves the listener if the chosen address changed.
    func refreshAddresses() {
        refreshInterfaces()
        Task { [weak self] in await self?.readTailscaleStatus() }
    }

    /// The part of `refreshAddresses` that needs no process: the interface list, with the Tailscale answer read last.
    private func refreshInterfaces() {
        addresses = RemoteNetwork.addresses(from: interfaces(), magicDNS: tailscaleStatus?.magicDNS, tailscaleIPs: tailscaleStatus?.ips ?? [])
        reconcile()
    }

    /// Runs `tailscale status` unless a read is already running, and moves the listener when the answer changed the picker.
    private func readTailscaleStatus() async {
        guard !reading else {
            readQueued = true
            return
        }
        reading = true
        let status = await tailscale()
        reading = false
        if status != tailscaleStatus {
            tailscaleStatus = status
            addresses = RemoteNetwork.addresses(from: interfaces(), magicDNS: status?.magicDNS, tailscaleIPs: status?.ips ?? [])
            reconcile()
        }
        if readQueued {
            readQueued = false
            await readTailscaleStatus()
        } else {
            updateRetry()
        }
    }

    /// The network or the clock changed. Several triggers for one change make one read.
    private func networkChanged() {
        debounce?.cancel()
        debounce = Task { [weak self, delay = timing.debounce] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            retrySince = .now
            refreshAddresses()
        }
    }

    /// Whether the listener is not where the settings want it and looking again can fix that: the saved Tailscale name is not an address of
    /// this Mac yet, or the last start on a bind address failed.
    var needsRetry: Bool {
        guard settings.config.remote.enabled, server != nil else { return false }
        if case .waiting = endpoint { return true }
        return bindFailed && endpoint.bindIP != nil
    }

    /// Starts the retry loop while `needsRetry`, and ends it when the listener matches, remote is off or the setting is a front.
    private func updateRetry() {
        guard needsRetry else {
            retry?.cancel()
            retry = nil
            return
        }
        guard retry == nil else { return }
        retry = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.nextRetryDelay() else { return }
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, needsRetry else { break }
                refreshInterfaces()
                await settled()
                await readTailscaleStatus()
                await settled()
            }
            guard !Task.isCancelled, let self else { return }
            retry = nil
        }
    }

    private func nextRetryDelay() -> Duration {
        ContinuousClock.now - retrySince >= timing.slowAfter ? timing.slowRetry : timing.retry
    }

    /// What the Devices page says next to Status while the server listens: the address, or why it is not the one asked for.
    nonisolated static func listeningLine(endpoint: RemoteEndpoint, port: Int) -> (text: String, waiting: Bool) {
        switch endpoint {
        case .direct(let ip, _): return ("Listening on \(ip):\(port) (HTTPS)", false)
        case .front, .none: return ("Listening on 127.0.0.1:\(port)", false)
        case .waiting(let host):
            return ("\(host) is not an address of this Mac yet. ironpet waits for Tailscale and listens on 127.0.0.1:\(port) until then. To use your own front at this name, enter https://\(host).", true)
        }
    }

    /// The Mac's name for the Allow bubble and the device list.
    var machineName: String { Self.machineName(settings.config.remote.machineName) }

    nonisolated static func machineName(_ saved: String) -> String {
        let trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (Host.current().localizedName ?? ProcessInfo.processInfo.hostName) : trimmed
    }

    /// The link on screen: `ironpet://pair?u=<base URL>&c=<code>&f=<certificate hash>`, built from the current endpoint. Nil without a code or an address.
    var pairingLink: String? {
        guard let code = pairing, let base = endpoint.baseURL(port: settings.config.remote.port) else { return nil }
        return Self.pairingLink(baseURL: base, code: code, pin: endpoint.pinsCertificate)
    }

    // MARK: Pairing

    /// Makes a code when the page needs one: the page is open, the server is up, nothing is on screen and five wrong codes did not just close the pairing.
    func ensurePairing() {
        guard pageOpen, case .listening = status, pairing == nil, pairingNote == nil else { return }
        startPairing()
    }

    /// Regenerate code: the old code stops working.
    func startPairing() {
        pairingNote = nil
        service.closePairing()
        let code = service.newPairingCode()
        pairing = code
        expiry?.cancel()
        let wait = max(1, code.expires.timeIntervalSinceNow)
        expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.pairing = nil
            self?.ensurePairing()
        }
    }

    /// The Devices page appeared: show a code as soon as the server is up, and keep the status lines current while it is open.
    func pageAppeared() {
        pageOpen = true
        watchSyncClients()
        ensurePairing()
        statusTicker?.cancel()
        statusTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.statusRefresh)
                guard !Task.isCancelled, let self else { return }
                self.refreshStatus()
            }
        }
    }

    /// The Devices page went away: the code stops working and the status is no longer read.
    func pageDisappeared() {
        statusTicker?.cancel()
        statusTicker = nil
        stopPairing()
    }

    func stopPairing() {
        pageOpen = false
        expiry?.cancel()
        pairing = nil
        service.closePairing()
    }

    /// `ironpet://pair?u=<base URL>&c=<code>&f=<fingerprint>`. `f` is left out when `pin` is false, because a custom front has its own certificate.
    nonisolated static func pairingLink(baseURL: String, code: RemotePairingCode, pin: Bool = true) -> String? {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        var parts = URLComponents()
        parts.scheme = "ironpet"
        parts.host = "pair"
        var items = [URLQueryItem(name: "u", value: base), URLQueryItem(name: "c", value: code.code)]
        if pin { items.append(URLQueryItem(name: "f", value: code.fingerprint)) }
        parts.queryItems = items
        // Reserved characters inside a value, such as the ':' and '/' of a URL, stay as they are. Only '&', '=', '+' and '#' would break the link.
        return parts.string
    }

    /// The user typed a short code, or pasted the link that holds it, under "Pair with a code". A phone that is waiting with that code gets
    /// its Allow bubble. Returns the line to show.
    func submitShortCode(_ input: String) -> (matched: Bool, message: String) {
        switch service.submitShortCode(input) {
        case .matched(let name): return (true, "\(name) asked to pair. Check the six digits on its screen, then press Allow.")
        case .wrong: return (false, "No phone is waiting with that code. Check it on the phone, which shows it while it waits.")
        case .locked: return (false, "Too many wrong codes. Wait a minute and try again.")
        }
    }

    private func showPairing(_ request: RemotePairingRequest) {
        // A used code is gone, so the QR code on screen would only fail.
        pairing = nil
        let service = service
        bubbles.show(Announcer.remotePairingBubble(request, machine: machineName, allow: { service.decide(request.id, allow: true) },
                                                   deny: { service.decide(request.id, allow: false) }))
        chime()
    }

    /// A device paired with a code and is in. The code on screen is used up, and the notice offers Remove. This computer's own desktop app
    /// gets no notice.
    private func showPaired(_ device: RemoteDevice, local: Bool) {
        pairing = nil
        guard !local else { return }
        let service = service
        bubbles.show(BubbleBuilders.remotePairedBubble(device, machine: machineName, remove: { [weak self] in
            service.revoke(device.id)
            self?.bubbles.dismiss(BubbleBuilders.remotePairedID(device.id))
        }))
        chime()
    }

    // MARK: Pairing with another Mac

    /// Whether this Mac can pair to another one: the change log is open. The screenshot renderer shows the row too.
    var canPairWithMac: Bool { isPreview || syncClients?.nodeID != nil }
    private var isPreview = false

    /// Pairs this Mac to the Mac whose pairing link the user pasted, and starts syncing with it. `onWaiting` runs once the other Mac
    /// shows its Allow bubble. Returns the other Mac's name.
    func pairWithMac(link text: String, onWaiting: @escaping @Sendable () -> Void = {}) async throws -> String {
        guard let syncClients else { throw SyncClients.Refused("Sync is not available on this Mac.") }
        watchSyncClients()
        let link: PairingLink
        do { link = try PairingLink(parsing: text) } catch {
            throw SyncClients.Refused("That is not a pairing link. On the other Mac, open Settings › Devices and press Copy pairing link.")
        }
        // The app's own plain HTTP listener is on 127.0.0.1 only. An `http` link to another host is an `http://` front set in the other
        // Mac's address, which would send the token and the change log unencrypted.
        if link.baseURL.scheme?.lowercased() == "http", !["127.0.0.1", "localhost", "::1"].contains(link.baseURL.host ?? "") {
            throw SyncClients.Refused("That link is not encrypted. On the other Mac, set an https address in Settings › Devices, then copy the pairing link again.")
        }
        let name = try await syncClients.pair(link, deviceName: machineName, onWaiting: onWaiting).name
        refreshDevices()
        return name
    }

    // MARK: Devices

    func refreshDevices() {
        refreshStatus()
        // A device that was revoked takes the agent it registered with it.
        agentRecords?.registry.prune(devices: Set(devices.map(\.id)))
    }

    /// Reads the rows and their status again without pruning agents, so the page's timer never deletes an agent when a read fails.
    private func refreshStatus() {
        devices = service.devices
        rowsRead = service.currentTime
        rows = PairedDevices.rows(devices: devices, peers: service.store.peers.all(), named: service.store.syncedDevices(),
                                  summaries: service.store.peers.unseenSummaries(), now: rowsRead)
        keychainAccessNeeded = syncClients?.keychainAccessNeeded ?? false
        jobHostChoices = jobHost?.choices() ?? []
        if jobHost?.staleHost != nil, let host = jobHostChoices.first(where: \.isHost) {
            jobHostStaleNote = "The computer chosen before is gone. \(host.isThisMac ? "This Mac" : host.name) runs the background jobs now."
        } else {
            jobHostStaleNote = nil
        }
    }

    /// The Devices page closed: the summaries it showed are not shown again (#796).
    func markSummariesSeen() {
        let nodes = rows.filter { $0.summary != nil }.compactMap(\.nodeID)
        guard !nodes.isEmpty else { return }
        for node in nodes { service.store.peers.markSummarySeen(nodeID: node) }
        refreshStatus()
    }

    /// Makes `node` the Mac that runs the background jobs. The other Macs take it with their next sync.
    func setJobHost(_ node: String) {
        jobHost?.setHost(node)
        refreshStatus()
    }

    /// `SyncClients` may be made after this controller (tests attach it later), so the page hooks in again when it opens.
    private func watchSyncClients() {
        guard let syncClients else { return }
        syncClients.onChange = { [weak self] in self?.refreshStatus() }
        // Both Macs in a pair hold a token for each other (sync step 4): this Mac keeps the ones it gets, and gives the Macs it pairs to
        // one for itself while its server listens.
        service.peerTokens = syncClients.peerTokens
        service.onPeerTokenLocked = { [weak syncClients] in Task { @MainActor in syncClients?.peerTokenLocked() } }
        guard syncClients.issuer == nil else { return }
        syncClients.issuer = PeerTokenIssuer(service: service) { [weak self] in
            // `SyncClients` asks on the main actor, when it pairs or after a sync.
            MainActor.assumeIsolated { self?.peerEndpoint }
        }
    }

    /// Where another Mac reaches this one, for the token this Mac gives it. Nil while the server does not listen or has no address.
    private var peerEndpoint: ServerEndpoint? {
        guard case .listening = status, let base = endpoint.baseURL(port: settings.config.remote.port), let url = URL(string: base) else { return nil }
        return ServerEndpoint(baseURL: url, pin: endpoint.pinsCertificate ? service.identity.fingerprint : nil)
    }

    /// Allow Keychain access on the Devices page: reads the tokens with the Keychain dialog allowed and starts the loops that waited.
    func grantKeychainAccess() {
        Task { [weak self] in
            await self?.syncClients?.grantKeychainAccess()
            self?.refreshDevices()
        }
    }

    /// Removes a Mac this Mac paired to: the two stop syncing, and the other Mac is told to forget this one when it can be reached.
    /// Data already synced stays on both.
    func remove(peer nodeID: String) {
        if let syncClients {
            syncClients.remove(nodeID: nodeID)
        } else {
            // The screenshot renderer has no loops, only the row.
            service.store.peers.remove(nodeID: nodeID)
        }
        refreshDevices()
    }

    func revoke(_ id: String) {
        service.revoke(id)
        refreshDevices()
    }

    /// Allows or stops redacted screen text for one device. Only this switch on the Mac grants it.
    func setScreenAccess(_ id: String, granted: Bool) {
        service.setScreenAccess(id, granted: granted)
        refreshDevices()
    }

    /// Allows or stops running commands and changing files for one Mac or phone. `id` is the row `controlDeviceID(for:)` found.
    func setControlAccess(_ id: String, granted: Bool) {
        service.setControlAccess(id, granted: granted)
        refreshDevices()
    }

    /// Allows or stops Full control for one desktop app. `id` is the row `fullControlDeviceID(for:)` found.
    func setFullControlAccess(_ id: String, granted: Bool) {
        service.setFullControlAccess(id, granted: granted)
        refreshDevices()
    }

    /// The row the Full control switch of a Devices row writes, nil for a row with no switch (a phone, a watch or a Mac).
    func fullControlDeviceID(for row: PairedDeviceRow) -> String? { PairedDevices.fullControlDeviceID(for: row) }

    /// The row the control switch of a Devices row writes, nil for a row with no switch.
    func controlDeviceID(for row: PairedDeviceRow) -> String? { PairedDevices.controlDeviceID(for: row, devices: devices) }

    func screenReadsToday(_ id: String) -> Int { service.screenReadsToday(id) }

    func revokeAllAndRotate() {
        service.revokeAllAndRotate()
        pairing = nil
        refreshDevices()
        // The listener still presents the old certificate. `match` sees the new hash and restarts it.
        reconcile()
    }

    /// The command that points Tailscale at the loopback port, shown under Add custom address. Checked against `tailscale serve --help`
    /// of Tailscale 1.102, not run against a tailnet.
    static func serveCommand(port: Int) -> String { "tailscale serve --bg --https=443 http://127.0.0.1:\(port)" }
}
