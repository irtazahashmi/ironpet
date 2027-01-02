import Foundation
import IronPetKit

/// A device that runs chat sessions, as the paired phone knows it (sync step 4d): its name and kind for the labels of the Chats list
/// and the chat header, and the pairing the phone talks to it through.
struct PhoneSessionDevice: Equatable {
    enum Kind: Equatable {
        case phone, mac
        /// Not paired with this phone and with no `device` record here yet, so its kind is not known.
        case unknown
    }

    var node: String
    var name: String
    var kind: Kind
    var isThisPhone = false
    /// The Mac's pairing in the Keychain. Nil for this phone and for a device that is not paired with it.
    var pairing: PairedDevice?
    /// From the phone's view, as the Devices section shows it. Nil for this phone and for a device that is not paired with it.
    var state: SyncPeerState?

    var symbol: String {
        switch kind {
        case .phone: return SharedSymbols.sourceIPhone
        case .mac: return SharedSymbols.sourceMac
        case .unknown: return SharedSymbols.otherDevice
        }
    }
}

/// What the phone can do in a chat session.
enum PhoneSessionAccess: Equatable {
    /// A paired Mac runs it and is reachable: messages go to that Mac by session id and its agent answers there (decision 1).
    case online(PairedDevice)
    /// Nothing can be sent. The text says why, for the notice above the input.
    case readOnly(String)
}

/// The devices whose sessions the paired phone shows: itself, each Mac in the Keychain with its row in `sync_peers`, each other
/// device that synced its name (`SyncLog.device`), and an unnamed device for any other node. A Mac is reachable exactly when the Devices
/// section says so (decision 3: a direct peer that synced within `SyncPeerRecord.reachableWindow`). The phone has no other phone as a
/// peer, so another phone's sessions are read-only with that phone's name.
struct PhoneSessionDevices {
    static let unknownName = "Another device"

    var thisNode: String?
    var thisName: String
    var devices: [String: PhoneSessionDevice]
    var now: Date

    /// `named` are the devices' own `device` records. A paired Mac keeps the name the Devices section shows.
    init(thisNode: String?, thisName: String, pairings: PairedDevices, records: [SyncPeerRecord], named: [SyncedDevice] = [], now: Date) {
        self.thisNode = thisNode
        self.thisName = thisName
        self.now = now
        var found: [String: PhoneSessionDevice] = [:]
        for device in named where device.node != thisNode {
            found[device.node] = PhoneSessionDevice(node: device.node, name: device.name, kind: device.kind == .mac ? .mac : .phone)
        }
        for pairing in pairings.devices {
            // A pairing made before node ids were exchanged learns its node from the Mac's row after the first sync.
            let record = records.first { pairing.nodeID != nil && $0.nodeID == pairing.nodeID } ?? records.first { $0.deviceID == pairing.deviceID }
            guard let node = pairing.nodeID ?? record?.nodeID, node != thisNode else { continue }
            found[node] = PhoneSessionDevice(node: node, name: record?.name ?? pairing.displayName, kind: .mac, pairing: pairing,
                                             state: record?.state(now: now) ?? .unreachable(since: nil))
        }
        devices = found
    }

    /// The device that runs a session of `owner`. Nil, or this phone's node, is this phone.
    func device(_ owner: String?) -> PhoneSessionDevice {
        guard let owner, owner != thisNode else { return PhoneSessionDevice(node: thisNode ?? "", name: thisName, kind: .phone, isThisPhone: true) }
        return devices[owner] ?? PhoneSessionDevice(node: owner, name: Self.unknownName, kind: .unknown)
    }

    /// The sessions the Chats list shows: the ones a Mac or another device of the server runs. A chat that ran on a phone, this one
    /// before the update or another one, cannot be continued by anything, so it is left out.
    func listed(_ sessions: [ChatSessionSummary]) -> [ChatSessionSummary] {
        sessions.filter { device($0.owner.isEmpty ? nil : $0.owner).kind != .phone }
    }

    /// The labels for the tool rows of a session of `owner`: this phone and every device it knows, by node id.
    func ranOnLabels(sessionOwner owner: String?) -> RanOnLabels {
        var names = devices.mapValues(\.name)
        if let thisNode { names[thisNode] = thisName }
        return RanOnLabels(sessionOwner: owner ?? thisNode, names: names, unknownName: Self.unknownName)
    }

    /// Whether the phone can chat in a session of `owner`, and the notice when it cannot.
    func access(owner: String?) -> PhoneSessionAccess {
        let device = device(owner)
        guard let pairing = device.pairing else {
            // Another phone has no server, so nothing can send into its sessions (decision 2).
            if device.kind == .phone { return .readOnly("This chat runs on \(device.name). Continue it there.") }
            return .readOnly("\(device.name) is not paired with this iPhone. This chat is read-only.")
        }
        switch device.state {
        case .reachable?:
            return .online(pairing)
        case .unreachable(let since?)?:
            return .readOnly("\(device.name) is unreachable since \(Self.moment(since, now: now)). This chat is read-only.")
        case .unreachable(nil)?, nil:
            return .readOnly("\(device.name) has not synced with this iPhone yet. This chat is read-only.")
        }
    }

    /// "18:05" today, "yesterday 18:05", or the date and time further back (mockup 03).
    static func moment(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        var time = Date.FormatStyle(date: .omitted, time: .shortened)
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(time) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday \(date.formatted(time))"
        }
        var full = Date.FormatStyle(date: .abbreviated, time: .shortened)
        full.calendar = calendar
        full.timeZone = calendar.timeZone
        return date.formatted(full)
    }

    /// The label of each device's open chat, by session id, for the Chats list (mockup 01a). This phone's open chat is its own.
    func labels(current: [CurrentChatSession]) -> [String: PhoneSessionDevice] {
        var labels: [String: PhoneSessionDevice] = [:]
        for open in current {
            // A device's record says what that device shows. Agents other than agent 1 have their own chats; any open one labels.
            labels[open.session] = device(open.node)
        }
        return labels
    }
}
