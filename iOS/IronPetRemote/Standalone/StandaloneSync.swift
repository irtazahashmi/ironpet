import Foundation
import IronPetKit
import Observation
import UIKit

/// The paired phone's one connection to its one server. A run sends the queued edits in order and then pulls what changed on the
/// server into the cache (`PhoneSync`). It runs when the app opens or comes to the front, every 60 s while it is in front, shortly
/// after the user makes an edit, and when the server says something changed (`SyncNudge`). A phone with no server makes none.
@MainActor @Observable
final class StandaloneSync {
    @ObservationIgnored let database: StandaloneDatabase
    /// The edits that wait for the server, and what writes them with the cache row they change.
    @ObservationIgnored let queue: PhoneEditQueue
    @ObservationIgnored let edits: PhoneEdits
    /// The recordings that wait for the server. They count as waiting changes next to the queued edits.
    @ObservationIgnored private let recordings: MeetingRecordingQueue?
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let audio: MeetingAudioSync?
    @ObservationIgnored private let applied: () -> Void
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private let debounce: Duration
    /// Bumped after each run, so the tabs that read the cache read it again.
    private(set) var revision = 0
    /// When the last pull reached the end, or nil when none did. Settings shows it.
    private(set) var lastPulled: Date?
    /// The edits and recordings that wait for the server.
    private(set) var waiting = 0
    /// What the runs say about the server, for the strip and "Updated 5 min ago" on the tabs that read the cache. It starts from the
    /// last success `sync_peers` kept, so a launch with the server away still shows when it last synced.
    let health = NetworkHealth.configuredForLaunch()
    /// The Mac chat the Chats list opened, and what it offers on the server.
    let macChats = MacChats()
    /// Whether the latest run reached the server. Nil before the first run ends.
    @ObservationIgnored private var reachable: Bool?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var again = false
    /// Counts started runs, so a run that was stopped or replaced does not end the state of the run after it.
    @ObservationIgnored private var runID = 0
    @ObservationIgnored private var knownEdits = 0
    @ObservationIgnored private var audioRun: Task<Void, Never>?

    /// `applied` is called after a run that changed something here, so the inbox count follows.
    /// `audio`, when given, runs after each run that worked: the audio of meetings follows their records (sync step 7c).
    init(model: AppModel, database: StandaloneDatabase, directory: URL, recordings: MeetingRecordingQueue? = nil,
         audio: MeetingAudioSync? = nil, interval: Duration = .seconds(60), debounce: Duration = .seconds(2), applied: @escaping () -> Void = {}) {
        self.model = model
        self.database = database
        self.recordings = recordings
        self.audio = audio
        self.applied = applied
        self.interval = interval
        self.debounce = debounce
        queue = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: Self.key(model.server))
        edits = PhoneEdits(database: database, queue: queue)
        knownEdits = queue.count
        queue.observe { [weak self] in Task { @MainActor in self?.queueChanged() } }
        refreshWaiting()
        refreshHealth()
    }

    /// What names a pairing for the queue file: a new pairing, or a new token, starts with an empty queue.
    static func key(_ server: PairedDevice?) -> String {
        server.map { PhoneEditQueue.key(deviceID: $0.deviceID, token: $0.token) } ?? "none"
    }

    /// Makes the queue follow the pairing the phone has now.
    func followPairing() {
        running?.cancel(); running = nil
        runID += 1
        queue.use(pairing: Self.key(model?.server))
        knownEdits = queue.count
        refreshWaiting()
    }

    private func refreshWaiting() {
        let count = queue.count + (recordings?.pending.filter { $0.failure == nil }.count ?? 0)
        if count != waiting { waiting = count }
    }

    /// An edit was made or sent. A new edit starts a run after `debounce`, so a burst of edits goes in one.
    private func queueChanged() {
        let count = queue.count
        let grew = count > knownEdits
        knownEdits = count
        refreshWaiting()
        guard grew, started else { return }
        pending?.cancel()
        let wait = debounce
        pending = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.syncNow()
        }
    }

    /// Passes the server's state to `health`: the newest success `sync_peers` holds for it, and whether its latest run worked. No run
    /// yet leaves the reachability as it was.
    func refreshHealth() {
        let records = database.peers.all()
        let last = model?.server.flatMap { device in
            (records.first { device.nodeID != nil && $0.nodeID == device.nodeID } ?? records.first { $0.deviceID == device.deviceID })?.lastSuccess
        }
        lastPulled = last
        health.reportSync(lastSuccess: last, reachable: model?.server == nil ? true : reachable)
    }

    /// The server this phone is paired with, as the lists of Macs take it.
    var pairings: [PairedDevice] { model?.server.map { [$0] } ?? [] }

    /// Whether the server answered its latest run. A server with no run yet counts as reachable, so the first chat is not refused.
    func isReachable(deviceID: String) -> Bool { reachable ?? true }

    // MARK: Runs

    /// Runs now and then every `interval`, until `stop`. Called again while started, it only runs now.
    func start() {
        guard !started else { syncNow(); return }
        started = true
        syncNow()
        let interval = interval
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.syncNow()
            }
        }
    }

    func stop() {
        started = false
        timer?.cancel(); timer = nil
        pending?.cancel(); pending = nil
        running?.cancel(); running = nil
        runID += 1
        audioRun?.cancel(); audioRun = nil
        again = false
    }

    /// Runs once now, or once more after the run going on. Does nothing while stopped or with no server.
    func syncNow() {
        guard started, let server = model?.server else { return }
        guard running == nil else { again = true; return }
        queue.use(pairing: Self.key(server))
        let (database, queue, edits) = (database, queue, edits)
        runID += 1
        let id = runID
        running = Task { [weak self] in
            let client = IronPetClient(endpoint: server.endpoint, token: server.token)
            let work = Task.detached { () -> Result<PhoneSync.Report, any Error> in
                do { return .success(try await PhoneSync.run(database: database, client: client, queue: queue, edits: edits)) } catch { return .failure(error) }
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            self?.finish(result, server: server, client: client, run: id)
        }
    }

    private func finish(_ result: Result<PhoneSync.Report, any Error>, server: PairedDevice, client: IronPetClient, run: Int) {
        // A run that was stopped, or made stale by a new pairing, ends without touching the state of the run that replaced it.
        guard started, run == runID else { return }
        running = nil
        var node = server.nodeID
        switch result {
        case .success(let report):
            if let learned = report.serverNode, learned != server.nodeID {
                node = learned
                model?.learnedNode(learned, deviceID: server.deviceID)
            }
            reachable = true
            record(server, node: node, worked: true)
            if report.applied > 0 { applied() }
            startAudio(client: client, node: node)
        case .failure(let error):
            if error is CancellationError { break }
            NSLog("ironpet: sync with the server failed, trying again later: %@", error.localizedDescription)
            // A server that answered with an error of its own is reachable; only a failure to get through counts as away.
            reachable = !RequestRetry.isTransient(error)
            record(server, node: node, worked: false)
            if (error as? ClientError) == .unauthorized { revoked(deviceID: server.deviceID) }
        }
        revision += 1
        refreshWaiting()
        refreshHealth()
        if again {
            again = false
            syncNow()
        }
    }

    /// Keeps the outcome in `sync_peers`, so the time of the last success survives a launch.
    private func record(_ server: PairedDevice, node: String?, worked: Bool) {
        guard let node else { return }
        var device = server
        device.nodeID = node
        guard let record = device.peerRecord else { return }
        if worked { try? database.peers.recordSuccess(record, at: Date()) } else { try? database.peers.recordFailure(record, at: Date()) }
    }

    /// One audio pass, unless one is going on. A pass that fails leaves its part files, and the next run's pass goes on from them.
    private func startAudio(client: IronPetClient, node: String?) {
        guard audioRun == nil, let audio else { return }
        audioRun = Task { [weak self] in
            do { _ = try await audio.run(peer: client, peerNode: node) } catch is CancellationError {} catch {
                NSLog("ironpet: meeting audio sync failed, trying again later: %@", error.localizedDescription)
            }
            self?.audioRun = nil
        }
    }

    /// The server answered 401: the user removed this phone there, so its token is revoked. The phone forgets the pairing.
    func revoked(deviceID: String) {
        guard model?.server?.deviceID == deviceID else { return }
        model?.handleUnauthorized()
    }

    // MARK: Settings

    /// The devices that run the sessions the phone shows, with whether each is reachable now (sync step 4d). It changes after each run.
    func sessionDevices(thisDevice: String, now: Date = Date()) -> PhoneSessionDevices {
        _ = revision
        return PhoneSessionDevices(thisNode: database.nodeID, thisName: thisDevice, pairings: model?.server.map { PairedDevices([$0]) } ?? PairedDevices(),
                                   records: database.peers.all(), named: LocalChatStore(database: database).devices(), now: now)
    }

    /// The user renamed this phone. The name is kept in `PhoneDeviceName`, which the pairing sends; nothing is logged.
    func rename(_ name: String) { revision += 1 }

    /// The rows of the Devices section: this phone, then the server with its status.
    func rows(thisDevice: String, now: Date = Date()) -> [DeviceRow] {
        _ = revision
        guard let model else { return [] }
        return DeviceRow.remoteRows(thisDevice: thisDevice, pairings: model.pairings, currentReachable: reachable)
    }

    /// A computer paired from Settings. It replaces the server, and the tabs switch to it.
    func add(_ device: PairedDevice) throws {
        try model?.addPairing(device)
        followPairing()
        revision += 1
    }

    /// The user removed the server: the pairing goes, and `AppModel.forget` asks the server to forget this phone. What was pulled stays.
    func remove(deviceID: String) async {
        model?.forget(deviceID: deviceID)
        followPairing()
        macChats.close()
        reachable = nil
        refreshHealth()
        revision += 1
    }
}

/// One line of a Devices section (mockup 04a): an icon, a name, a status line under it and an optional label at the end.
struct DeviceRow: Identifiable, Equatable {
    static let thisDeviceID = "this-device"

    var id: String
    var name: String
    var kind: SyncPeerKind
    var status: String?
    /// "This device", or "In use" for the Mac the phone talks to.
    var trailing: String?

    var isThisDevice: Bool { id == Self.thisDeviceID }
    var symbol: String {
        switch kind {
        case .phone: return "iphone"
        case .mac, .windows: return "laptopcomputer"
        case .watch: return "applewatch"
        }
    }

    /// The list while no sync runs: this phone, then the paired server. The phone talks to one server and keeps no sync state, so
    /// only that Mac has a status, from the last answer it gave.
    static func remoteRows(thisDevice: String, pairings: PairedDevices, currentReachable: Bool?) -> [DeviceRow] {
        var rows = [DeviceRow(id: thisDeviceID, name: thisDevice, kind: .phone, status: SyncPeerState.reachable.label(), trailing: "This device")]
        let current = pairings.current?.deviceID
        for device in pairings.devices {
            let inUse = device.deviceID == current
            let status = inUse ? currentReachable.map { $0 ? "Reachable" : "Unreachable" } : nil
            rows.append(DeviceRow(id: device.deviceID, name: device.displayName, kind: .mac, status: status, trailing: inUse ? "In use" : nil))
        }
        return rows
    }
}

extension PairedDevice {
    /// The Mac's name from pairing, or its host for a pairing made before names were sent.
    var displayName: String { name ?? endpoint.baseURL.host ?? "Mac" }
}
