import Foundation
import IronPetKit

/// One row of "Devices paired with <Mac>" on the Devices page: a device that paired to this Mac (a phone or a Mac, from
/// `remote_devices`) or a Mac this Mac paired to (an outbound row of `sync_peers`), with its status from this Mac's view.
package struct PairedDeviceRow: Equatable, Identifiable {
    package enum Link: Equatable {
        /// The device paired to this Mac and holds one of its tokens. Revoke takes the token back.
        case inbound(RemoteDevice)
        /// This Mac paired to that Mac and runs the sync loop. Remove stops it and tells the other Mac.
        case outbound(SyncPeerRecord)
    }

    package var link: Link
    package var state: SyncPeerState
    /// The name the phone itself logged (`SyncLog.device`). It replaces the name given at pairing, so a rename on the phone shows here.
    package var syncedName: String?
    /// What the first sync with this device brought and merged, until the user has seen it (#796).
    package var summary: SyncSummary?

    /// The node id of the device, when known.
    package var nodeID: String? {
        switch link {
        case .inbound(let device): return device.nodeID
        case .outbound(let peer): return peer.nodeID
        }
    }

    /// What the Devices list calls the kind of device: the Swift Mac app that is a client of this server is "This Mac's app".
    package var kindLabel: String {
        switch link {
        case .inbound(let device):
            switch device.kind {
            case .desktop: return "This Mac's app"
            case .mac: return "Mac"
            case .phone: return "iPhone"
            case .windows: return "Desktop app"
            case .watch: return "Apple Watch"
            }
        case .outbound: return "Mac"
        }
    }

    package var id: String {
        switch link {
        case .inbound(let device): return device.id
        case .outbound(let peer): return "peer:\(peer.nodeID)"
        }
    }

    package var name: String {
        switch link {
        case .inbound(let device): return syncedName ?? device.name
        case .outbound(let peer): return peer.name
        }
    }
}

package enum PairedDevices {
    /// The devices that paired to this Mac, in the order of `devices`, then the Macs this Mac paired to, in the order of `peers`.
    ///
    /// A device that paired to this Mac is reachable when it reached this Mac within `SyncPeerRecord.reachableWindow`: its last sync
    /// (`sync_peers`) or, for a phone that does not sync, any request with its token (`lastSeen`, kept to 30 s). A Mac this
    /// Mac paired to is reachable when the loop's last run worked within that window. Otherwise it is unreachable since that time
    /// (decision 5 of sync step 3).
    package static func rows(devices: [RemoteDevice], peers: [SyncPeerRecord], named: [SyncedDevice] = [], summaries: [PairingSummary] = [],
                              now: Date) -> [PairedDeviceRow] {
        // The token this Mac gave a Mac it paired to is part of that pairing's row, so it has no row of its own (sync step 4).
        let outboundNodes = Set(peers.filter { $0.direction == .outbound }.map(\.nodeID))
        let inbound = devices.filter { device in !(device.kind == .mac && device.nodeID.map(outboundNodes.contains) == true) }.map { device -> PairedDeviceRow in
            let synced = peers.first { $0.direction == .inbound && $0.deviceID == device.id }?.lastSuccess
            let contact = [synced, device.lastSeen].compactMap { $0 }.max()
            let syncedName = device.kind == .phone ? device.nodeID.flatMap { node in named.first { $0.node == node && $0.kind == .phone }?.name } : nil
            return PairedDeviceRow(link: .inbound(device), state: state(lastContact: contact, now: now), syncedName: syncedName,
                                   summary: device.nodeID.flatMap { node in summaries.first { $0.nodeID == node }?.summary })
        }
        let outbound = peers.filter { $0.direction == .outbound }.map { peer in
            PairedDeviceRow(link: .outbound(peer), state: peer.state(now: now), syncedName: nil, summary: summaries.first { $0.nodeID == peer.nodeID }?.summary)
        }
        return inbound + outbound
    }

    /// The id of the `remote_devices` row that "Run commands and change files on this Mac" writes for a row, nil when the row has no switch.
    /// An inbound Mac or phone row is that row. For a Mac this Mac paired to, the calls come in with the token this Mac gave it, which is a
    /// hidden row of kind `.mac` with the peer's node id. A watch and a Mac that holds no token of this Mac have no switch.
    package static func controlDeviceID(for row: PairedDeviceRow, devices: [RemoteDevice]) -> String? {
        switch row.link {
        case .inbound(let device): return device.kind == .mac || device.kind == .phone ? device.id : nil
        case .outbound(let peer): return devices.first { $0.kind == .mac && $0.nodeID == peer.nodeID }?.id
        }
    }

    /// The id of the `remote_devices` row that "Full control" writes for a row, nil when the row has no switch. Only an inbound desktop app
    /// (kind `.windows`) has it. A phone, a watch and a Mac have none, and neither has a Mac this Mac paired to.
    package static func fullControlDeviceID(for row: PairedDeviceRow) -> String? {
        switch row.link {
        case .inbound(let device): return device.kind == .windows ? device.id : nil
        case .outbound: return nil
        }
    }

    package static func state(lastContact: Date?, now: Date) -> SyncPeerState {
        if let lastContact, now.timeIntervalSince(lastContact) <= SyncPeerRecord.reachableWindow { return .reachable }
        return .unreachable(since: lastContact)
    }

    /// The status line of a row: "Reachable", "Unreachable since today 09:12", "Unreachable since Dec 4, 2026 at 09:12", or
    /// "Not reached yet" for a device that never reached this Mac.
    package static func statusText(_ state: SyncPeerState, now: Date, calendar: Calendar = .current) -> String {
        switch state {
        case .reachable: return "Reachable"
        case .unreachable(nil): return "Not reached yet"
        case .unreachable(let since?): return "Unreachable since \(moment(since, now: now, calendar: calendar))"
        }
    }

    /// "today 09:12", "yesterday 18:40" or "Dec 4, 2026 at 09:12", in the user's locale.
    package static func moment(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        var time = Date.FormatStyle(date: .omitted, time: .shortened)
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) { return "today \(date.formatted(time))" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday \(date.formatted(time))"
        }
        var full = Date.FormatStyle(date: .abbreviated, time: .shortened)
        full.calendar = calendar
        full.timeZone = calendar.timeZone
        return date.formatted(full)
    }
}
