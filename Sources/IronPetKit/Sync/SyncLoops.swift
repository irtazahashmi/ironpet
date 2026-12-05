import Foundation

/// One `SyncLoop` per Mac the standalone phone is paired with, each with its own timer, debounce and resume (sync step 3c).
///
/// `update` follows the Keychain list: a new pairing gets a loop, a removed one has its loop stopped, and a new token for the same Mac
/// (paired again) replaces the loop. A loop that pulled changes from its Mac asks the others to sync now, so a change from Mac A reaches
/// Mac B without waiting for B's timer (sync is pairwise, decision 1).
@MainActor
public final class SyncLoops {
    /// Makes the loop for a pairing. The caller sets its registration, `onSynced` and `onPeerNode`; `SyncLoops` wraps `onSynced`.
    public typealias Make = (PairedDevice) -> SyncLoop

    private struct Entry {
        var device: PairedDevice
        var loop: SyncLoop
    }

    private let make: Make
    private var entries: [String: Entry] = [:]
    /// The order of `update`, so `deviceIDs` lists the loops as the Keychain does.
    private var order: [String] = []
    private var started = false

    public init(make: @escaping Make) { self.make = make }

    /// The device ids of the pairings that have a loop, in the order of the last `update`.
    public var deviceIDs: [String] { order }

    public func loop(deviceID: String) -> SyncLoop? { entries[deviceID]?.loop }

    /// Makes the loops match `devices`. A loop whose pairing is gone stops; a pairing whose endpoint or token changed gets a new loop. A
    /// node id learned by a sync changes neither, so it does not restart the loop. New loops start when the set is started.
    public func update(_ devices: [PairedDevice]) {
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
    public func remove(deviceID: String) {
        entries.removeValue(forKey: deviceID)?.loop.stop()
        order.removeAll { $0 == deviceID }
    }

    /// As `remove`, and returns once a run on its way has finished, so nothing records the Mac in `sync_peers` afterwards.
    public func removeAndWait(deviceID: String) async {
        guard let entry = entries.removeValue(forKey: deviceID) else { return }
        order.removeAll { $0 == deviceID }
        await entry.loop.stopAndWait()
    }

    /// Starts every loop: each syncs now and then on its own timer. Called again while started, each syncs now.
    public func start() {
        started = true
        for id in order { entries[id]?.loop.start() }
    }

    public func stop() {
        started = false
        for entry in entries.values { entry.loop.stop() }
    }

    private func syncOthers(than deviceID: String) {
        for (id, entry) in entries where id != deviceID { entry.loop.syncNow() }
    }
}

extension SyncPeerState {
    /// The status line under a paired device: "Reachable", "Unreachable since today 09:12", "Unreachable since yesterday 18:40",
    /// "Unreachable since 4 Dec 14:32", or "Not synced yet" for a peer that never synced.
    public func label(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch self {
        case .reachable:
            return "Reachable"
        case .unreachable(since: nil):
            return "Not synced yet"
        case .unreachable(since: let since?):
            let time = DateFormatter()
            time.locale = locale
            time.calendar = calendar
            time.timeZone = calendar.timeZone
            time.dateStyle = .none
            time.timeStyle = .short
            let clock = time.string(from: since)
            if calendar.isDate(since, inSameDayAs: now) { return "Unreachable since today \(clock)" }
            if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(since, inSameDayAs: yesterday) {
                return "Unreachable since yesterday \(clock)"
            }
            let day = DateFormatter()
            day.locale = locale
            day.calendar = calendar
            day.timeZone = calendar.timeZone
            day.setLocalizedDateFormatFromTemplate(calendar.isDate(since, equalTo: now, toGranularity: .year) ? "MMMd" : "yMMMd")
            return "Unreachable since \(day.string(from: since)) \(clock)"
        }
    }
}
