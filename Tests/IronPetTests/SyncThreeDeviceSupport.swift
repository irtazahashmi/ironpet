import Foundation
@testable import IronPetKit

// What `SyncThreeDeviceTests` uses to stand for a phone paired with two Macs. The app's phone has one server and neither type: they
// live here so those tests keep exercising the Mac's side of the sync with a second pairing.


/// One `SyncLoop` per Mac the standalone phone is paired with, each with its own timer, debounce and resume (sync step 3c).
///
/// `update` follows the Keychain list: a new pairing gets a loop, a removed one has its loop stopped, and a new token for the same Mac
/// (paired again) replaces the loop. A loop that pulled changes from its Mac asks the others to sync now, so a change from Mac A reaches
/// Mac B without waiting for B's timer (sync is pairwise, decision 1).
@MainActor
final class SyncLoops {
    /// Makes the loop for a pairing. The caller sets its registration, `onSynced` and `onPeerNode`; `SyncLoops` wraps `onSynced`.
    typealias Make = (PairedDevice) -> SyncLoop

    private struct Entry {
        var device: PairedDevice
        var loop: SyncLoop
    }

    private let make: Make
    private var entries: [String: Entry] = [:]
    /// The order of `update`, so `deviceIDs` lists the loops as the Keychain does.
    private var order: [String] = []
    private var started = false

    init(make: @escaping Make) { self.make = make }

    /// The device ids of the pairings that have a loop, in the order of the last `update`.
    var deviceIDs: [String] { order }

    func loop(deviceID: String) -> SyncLoop? { entries[deviceID]?.loop }

    /// Makes the loops match `devices`. A loop whose pairing is gone stops; a pairing whose endpoint or token changed gets a new loop. A
    /// node id learned by a sync changes neither, so it does not restart the loop. New loops start when the set is started.
    func update(_ devices: [PairedDevice]) {
        let ids = Set(devices.map(\.deviceID))
        for id in entries.keys where !ids.contains(id) { remove(deviceID: id) }
        for device in devices {
            if let entry = entries[device.deviceID] {
                if entry.device.endpoint == device.endpoint, entry.device.token == device.token {
                    entries[device.deviceID]?.device = device
                    continue
                }
                entry.loop.stop()
            }
            let loop = make(device)
            let synced = loop.onSynced
            let id = device.deviceID
            loop.onSynced = { [weak self] report in
                synced?(report)
                if report.applied > 0 { self?.syncOthers(than: id) }
            }
            entries[id] = Entry(device: device, loop: loop)
            if started { loop.start() }
        }
        order = devices.map(\.deviceID).filter { entries[$0] != nil }
    }

    /// Stops the loop of one pairing and drops it, as when the user removes the Mac. What it synced stays.
    func remove(deviceID: String) {
        entries.removeValue(forKey: deviceID)?.loop.stop()
        order.removeAll { $0 == deviceID }
    }

    /// As `remove`, and returns once a run on its way has finished, so nothing records the Mac in `sync_peers` afterwards.
    func removeAndWait(deviceID: String) async {
        guard let entry = entries.removeValue(forKey: deviceID) else { return }
        order.removeAll { $0 == deviceID }
        await entry.loop.stopAndWait()
    }

    /// Starts every loop: each syncs now and then on its own timer. Called again while started, each syncs now.
    func start() {
        started = true
        for id in order { entries[id]?.loop.start() }
    }

    func stop() {
        started = false
        for entry in entries.values { entry.loop.stop() }
    }

    private func syncOthers(than deviceID: String) {
        for (id, entry) in entries where id != deviceID { entry.loop.syncNow() }
    }
}

import Foundation

/// Where the phone keeps the requests to forget it that a removed Mac has not answered yet. Each entry is the whole pairing, token
/// included, so it belongs in the Keychain next to the pairings themselves.
protocol PendingForgetStorage: AnyObject {
    /// The waiting requests, oldest first. Empty when there are none or the item cannot be read.
    func loadForgets() -> [PairedDevice]
    /// Replaces the list. An empty list deletes the item.
    func saveForgets(_ list: [PairedDevice]) throws
}

/// The phone's side of decision 6 of sync step 3: a Mac the user removed is asked to forget this phone (`DELETE /v1/devices/me`) now
/// and, while it cannot be reached, again every `interval` until it answers. The Mac's own queue is `SyncClients` in IronPetCore.
///
/// A Mac that answers, or answers 401 because it already revoked the token, is done. Any other failure keeps the request. One send
/// runs at a time; a request during a send runs one more after it.
@MainActor
final class PendingForgets {
    typealias Forget = @Sendable (ServerEndpoint, String) async throws -> Void

    private let storage: any PendingForgetStorage
    private let interval: Duration
    private let forget: Forget
    private var timer: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var again = false

    init(storage: any PendingForgetStorage, interval: Duration = .seconds(60),
                forget: @escaping Forget = { try await IronPetClient(endpoint: $0, token: $1).revokeSelf() }) {
        self.storage = storage
        self.interval = interval
        self.forget = forget
    }

    /// The requests not answered yet.
    var pending: [PairedDevice] { storage.loadForgets() }

    /// Keeps the request for `device`, whose pairing the phone just dropped, and sends it. When the list cannot be written, the request
    /// gets one try now and is not kept.
    func add(_ device: PairedDevice) {
        var list = storage.loadForgets()
        list.removeAll { $0.deviceID == device.deviceID }
        list.append(device)
        do {
            try storage.saveForgets(list)
        } catch {
            NSLog("ironpet: could not keep the request for %@ to forget this phone; trying it once: %@", device.name ?? "the Mac",
                  error.localizedDescription)
            let forget = forget
            Task.detached { try? await forget(device.endpoint, device.token) }
            return
        }
        send()
    }

    /// Sends now and then every `interval`, until `stop`. Called again while started, it only sends now.
    func start() {
        send()
        guard timer == nil else { return }
        let interval = interval
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.send()
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Sends every waiting request and drops the ones that were answered.
    func send() {
        guard sending == nil else {
            again = true
            return
        }
        let list = storage.loadForgets()
        guard !list.isEmpty else { return }
        let forget = forget
        sending = Task { [weak self] in
            let answered = await Self.send(list, forget)
            guard let self else { return }
            if !answered.isEmpty {
                let left = storage.loadForgets().filter { entry in !answered.contains(entry) }
                do { try storage.saveForgets(left) } catch {
                    NSLog("ironpet: could not update the Macs still to tell about a removal: %@", error.localizedDescription)
                }
            }
            sending = nil
            if again {
                again = false
                send()
            }
        }
    }

    /// Returns once the sends started so far are done. Tests wait on it.
    func settled() async {
        while let sending { await sending.value }
    }

    private nonisolated static func send(_ list: [PairedDevice], _ forget: Forget) async -> [PairedDevice] {
        var answered: [PairedDevice] = []
        for entry in list {
            do {
                try await forget(entry.endpoint, entry.token)
                answered.append(entry)
            } catch ClientError.unauthorized {
                // The Mac already revoked the token, so it forgot this phone.
                answered.append(entry)
            } catch {}
        }
        return answered
    }
}

/// A `PendingForgetStorage` in memory, for tests and previews.
final class InMemoryPendingForgets: PendingForgetStorage, @unchecked Sendable { // `list` is touched only under `lock`.
    private let lock = NSLock()
    private var list: [PairedDevice] = []
    init() {}
    func loadForgets() -> [PairedDevice] { lock.withLock { list } }
    func saveForgets(_ list: [PairedDevice]) throws { lock.withLock { self.list = list } }
}
