import Foundation
import IronPetKit
import Observation
import UIKit

/// The standalone phone's sync with its computer: one `SyncLoop` for the server (`AppModel.server`), and one for each leaving pairing
/// (a phone that had several computers, or paired a new one) until its last run has sent this phone's changes. A phone with no
/// computer paired makes none.
@MainActor @Observable
final class StandaloneSync {
    @ObservationIgnored let loops: SyncLoops
    @ObservationIgnored let database: StandaloneDatabase
    /// Reads the names the devices synced (`SyncLog.device`) and logs this phone's.
    @ObservationIgnored private let chats: LocalChatStore
    @ObservationIgnored private weak var model: AppModel?
    /// Bumped after each run and each change of the list, so the Devices section reads `sync_peers` again.
    private(set) var revision = 0
    /// What the syncs say about the Macs, for the strip and "Updated 5 min ago" on the tabs that read this database. It changes
    /// after each run, and starts from the last success `sync_peers` kept, so a launch with the Mac away still shows when it last synced.
    let health = NetworkHealth.configuredForLaunch()
    /// The Mac chat the Chats list opened, and what it offers on each Mac.
    let macChats = MacChats()
    /// The latest outcome of each Mac's loop, by device id: true after a run that reached the Mac, false after one that did not.
    @ObservationIgnored private var outcomes: [String: Bool] = [:]
    /// The scopes of the chat messages that wait to be sent to a computer. A leaving computer is removed once none is left.
    @ObservationIgnored private let waitingScopes: (PairedDevice) -> [String]

    /// `applied` is called after a run that changed something here, so the inbox count follows. `deviceName` is the name the other
    /// devices show for this phone's sessions.
    /// `audio`, when given, is run by every loop after its records: the audio of meetings follows them (sync step 7c).
    init(model: AppModel, database: StandaloneDatabase, deviceName: String = PhoneDeviceName().current, audio: MeetingAudioSync? = nil,
         waitingScopes: @escaping (PairedDevice) -> [String] = { FileOutboxStore.waitingScopes(token: $0.token) },
         applied: @escaping () -> Void = {}) {
        self.model = model
        self.waitingScopes = waitingScopes
        self.database = database
        chats = LocalChatStore(database: database)
        chats.logDevice(name: deviceName)
        var bump: () -> Void = {}
        var ran: (String, Bool) -> Void = { _, _ in }
        var revoked: (String) -> Void = { _ in }
        var synced: (PairedDevice) -> Void = { _ in }
        loops = SyncLoops { [weak model] device in
            let peer = IronPetClient(endpoint: device.endpoint, token: device.token, node: database.nodeID)
            let loop = SyncLoop(local: database, peer: peer, registration: SyncLoop.Registration(store: database.peers, device: device))
            loop.audio = audio
            loop.onSynced = { report in
                ran(device.deviceID, true)
                synced(device)
                bump()
                if report.applied > 0 { applied() }
            }
            // A Mac that answered with an error of its own is reachable; only a failure to get through counts as away.
            loop.onFailed = { error in ran(device.deviceID, !RequestRetry.isTransient(error)); bump() }
            loop.onPeerNode = { node in model?.learnedNode(node, deviceID: device.deviceID) }
            loop.onUnauthorized = { revoked(device.deviceID) }
            return loop
        }
        bump = { [weak self] in self?.revision += 1 }
        ran = { [weak self] id, worked in self?.record(deviceID: id, worked: worked) }
        revoked = { [weak self] id in Task { await self?.revoked(deviceID: id) } }
        synced = { [weak self] device in self?.finishedRun(of: device) }
        follow(model.syncDevices)
    }

    /// A run of `device` ended in `onSynced`: it pulled and pushed in full. A leaving computer is removed now, unless a chat message
    /// still waits for it. The removal runs in a task, because `remove` waits for the run that is calling this.
    func finishedRun(of device: PairedDevice) {
        guard let model, let server = model.server, server.deviceID != device.deviceID,
              model.pairings.devices.contains(where: { $0.deviceID == device.deviceID }),
              waitingScopes(device).isEmpty else { return }
        Task { await remove(deviceID: device.deviceID) }
    }

    private func record(deviceID: String, worked: Bool) {
        outcomes[deviceID] = worked
        refreshHealth()
    }

    /// Passes the Macs' state to `health`: the newest success `sync_peers` holds for a paired Mac, and whether any paired Mac's latest
    /// run worked. No Mac, or no run yet, leaves the reachability as it was.
    func refreshHealth() {
        let devices = model?.server.map { [$0] } ?? []
        let records = database.peers.all()
        let last = devices.compactMap { device in
            (records.first { device.nodeID != nil && $0.nodeID == device.nodeID } ?? records.first { $0.deviceID == device.deviceID })?.lastSuccess
        }.max()
        let results = devices.compactMap { outcomes[$0.deviceID] }
        // With no Mac left there is nothing to reach, so a strip left from the last one goes.
        health.reportSync(lastSuccess: last, reachable: devices.isEmpty ? true : results.isEmpty ? nil : results.contains(true))
    }

    /// The Macs this phone is paired with, in the Keychain's order.
    var pairings: [PairedDevice] { model?.pairings.devices ?? [] }

    /// Whether the Mac paired as `deviceID` answered its latest run. A Mac with no run yet counts as reachable, so the first chat is not refused.
    func isReachable(deviceID: String) -> Bool { outcomes[deviceID] ?? true }

    /// Makes the loops match the paired Macs. A Mac whose node id is known is in `sync_peers` from the start, so it lists before its
    /// first sync; one paired before node ids were exchanged is added when its first sync names it.
    func follow(_ devices: [PairedDevice]) {
        for record in devices.compactMap(\.peerRecord) { try? database.peers.upsert(record) }
        loops.update(devices)
        revision += 1
        forgetGoneMacs()
    }

    /// Drops what the state holds for a Mac that is no longer paired: its outcome and the Mac chat that was open on it.
    private func forgetGoneMacs() {
        let devices = model?.pairings.devices ?? []
        outcomes = outcomes.filter { id, _ in devices.contains { $0.deviceID == id } }
        if let open = macChats.open, !devices.contains(where: { $0.deviceID == open.pairing.deviceID }) { macChats.close() }
        refreshHealth()
    }

    /// A Mac paired from Settings. The list changes, and `follow` starts its loop.
    func add(_ device: PairedDevice) throws {
        try model?.addPairing(device)
        follow(model?.syncDevices ?? [])
    }

    /// The user renamed this phone, or cleared the name so the model name is back. Logs the name for the other devices to read on
    /// their next sync, and lists it here.
    func rename(_ name: String) {
        chats.logDevice(name: name)
        revision += 1
    }

    /// Starts the loops and sends the waiting requests to forget this phone, so a removed Mac that is back hears of it now.
    func start() {
        loops.start()
        model?.forgets.send()
    }
    func stop() { loops.stop() }

    /// Asks the loop of one Mac to sync now, as a change event of that Mac does. A Mac with no loop is ignored.
    func syncNow(deviceID: String) { loops.loop(deviceID: deviceID)?.syncNow() }

    /// The user removed a Mac (decision 6): its loop stops, the pairing and its row in `sync_peers` go, and the Mac is asked to forget
    /// this phone. Inbox items, memory and the rest synced from it stay.
    func remove(deviceID: String) async {
        guard let model, let device = model.pairings.devices.first(where: { $0.deviceID == deviceID }) else { return }
        // The pairing goes before the first suspension, so a `follow` while the loop's last run ends cannot make a new loop for the
        // Mac. Then the loop, so no run that ends later records the Mac again once its row is gone.
        model.forget(deviceID: deviceID)
        await drop(device)
    }

    /// The Mac answered 401: the user removed this phone there, so the Mac revoked its token. The phone forgets the Mac as `remove`
    /// does, without asking the Mac to forget it, which it already did. Data already synced stays.
    func revoked(deviceID: String) async {
        guard let model, let device = model.pairings.devices.first(where: { $0.deviceID == deviceID }) else { return }
        model.removePairing(deviceID: deviceID)
        await drop(device)
    }

    /// Stops the loop of a Mac whose pairing is gone and drops its row, after a run on its way ended, so nothing records it again.
    private func drop(_ device: PairedDevice) async {
        await loops.removeAndWait(deviceID: device.deviceID)
        for record in database.peers.all() where record.deviceID == device.deviceID || record.nodeID == device.nodeID {
            database.peers.remove(nodeID: record.nodeID)
        }
        revision += 1
        forgetGoneMacs()
    }

    /// The devices that run the sessions the phone shows, with whether each is reachable now (sync step 4d). It changes after each run.
    func sessionDevices(thisDevice: String, now: Date = Date()) -> PhoneSessionDevices {
        _ = revision
        return PhoneSessionDevices(thisNode: database.nodeID, thisName: thisDevice, pairings: model?.server.map { PairedDevices([$0]) } ?? PairedDevices(),
                                   records: database.peers.all(), named: chats.devices(), now: now)
    }

    /// The first sync with a Mac that the user has not seen the summary of yet (#796), oldest first. Nil when there is none.
    var pendingSummary: PairingSummaryItem? {
        _ = revision
        let known = database.peers.all()
        return database.peers.unseenSummaries().first.map { item in
            PairingSummaryItem(nodeID: item.nodeID, name: known.first { $0.nodeID == item.nodeID }?.name ?? "your computer", summary: item.summary)
        }
    }

    /// The user closed the summary of `nodeID`: it is not shown again, on this launch or the next.
    func summarySeen(nodeID: String) {
        database.peers.markSummarySeen(nodeID: nodeID)
        revision += 1
    }

    /// The rows of the Devices section: this phone, then each paired Mac with its status.
    func rows(thisDevice: String, now: Date = Date()) -> [DeviceRow] {
        _ = revision
        guard let model else { return [] }
        return DeviceRow.rows(thisDevice: thisDevice, pairings: model.pairings, records: database.peers.all(), now: now)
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

    /// The status of a computer that is not the server.
    static let leavingStatus = "Sends its last changes, then it is removed"

    var isThisDevice: Bool { id == Self.thisDeviceID }
    var symbol: String {
        switch kind {
        case .phone: return "iphone"
        case .mac, .windows: return "laptopcomputer"
        case .watch: return "applewatch"
        }
    }

    /// The phone's list: this phone, then each Mac in the Keychain, with its state from `sync_peers` (decision 5: reachable
    /// when the last success is under 2 minutes old). A Mac with no row yet has not synced.
    static func rows(thisDevice: String, pairings: PairedDevices, records: [SyncPeerRecord], now: Date) -> [DeviceRow] {
        var rows = [DeviceRow(id: thisDeviceID, name: thisDevice, kind: .phone, status: SyncPeerState.reachable.label(), trailing: "This device")]
        for device in pairings.devices {
            let record = records.first { device.nodeID != nil && $0.nodeID == device.nodeID } ?? records.first { $0.deviceID == device.deviceID }
            let state = record?.state(now: now) ?? .unreachable(since: nil)
            // Every pairing but the server is leaving: it gets this phone's last changes and is then removed.
            let leaving = pairings.current?.deviceID != device.deviceID
            rows.append(DeviceRow(id: device.deviceID, name: record?.name ?? device.displayName, kind: .mac,
                                  status: leaving ? Self.leavingStatus : state.label(now: now)))
        }
        return rows
    }

    /// The list while no sync runs: this phone, then each Mac in the Keychain. The phone talks to one Mac at a time and keeps no sync state, so
    /// only that Mac has a status, from the last answer it gave.
    static func remoteRows(thisDevice: String, pairings: PairedDevices, currentReachable: Bool?) -> [DeviceRow] {
        var rows = [DeviceRow(id: thisDeviceID, name: thisDevice, kind: .phone, status: SyncPeerState.reachable.label(), trailing: "This device")]
        let current = pairings.current?.deviceID
        for device in pairings.devices {
            let inUse = device.deviceID == current
            let status = inUse ? currentReachable.map { $0 ? "Reachable" : "Unreachable" } : Self.leavingStatus
            rows.append(DeviceRow(id: device.deviceID, name: device.displayName, kind: .mac, status: status, trailing: inUse ? "In use" : nil))
        }
        return rows
    }
}

extension PairedDevice {
    /// The Mac's name from pairing, or its host for a pairing made before names were sent.
    var displayName: String { name ?? endpoint.baseURL.host ?? "Mac" }
}

/// What the sheet after a first sync shows: the Mac, and what came from it and was merged.
struct PairingSummaryItem: Identifiable, Equatable {
    var nodeID: String
    var name: String
    var summary: SyncSummary
    var id: String { nodeID }
}
