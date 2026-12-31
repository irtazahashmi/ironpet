import Foundation
import IronPetKit

/// One Mac in the job host picker.
package struct JobHostChoice: Equatable, Identifiable {
    package var node: String
    package var name: String
    package var isThisMac: Bool
    /// Whether this Mac is the job host now.
    package var isHost: Bool

    package var id: String { node }

    package init(node: String, name: String, isThisMac: Bool, isHost: Bool) {
        self.node = node
        self.name = name
        self.isThisMac = isThisMac
        self.isHost = isHost
    }
}

/// Which Mac runs the background jobs (`JobHost`). The timers ask `runsJobs` on every tick, and Settings → Devices lists the Macs and
/// changes the host. Nothing is cached: a host another Mac recorded counts from the next tick after the sync applied it.
@MainActor
package final class JobHostAPI {
    private let database: Database
    private let thisNode: String?
    private let thisName: () -> String

    package init(database: Database, thisName: @escaping () -> String = { ProcessInfo.processInfo.hostName }) {
        self.database = database
        thisNode = NodeIdentity.nodeID(in: database)
        self.thisName = thisName
    }

    /// The node id of the job host. Nil only for a database without a node id that knows no Mac.
    package var hostNode: String? { JobHost.hostNode(database, thisNode: thisNode) }

    /// Whether this Mac runs the jobs. True when this install has no node id, as in a test host with no sync tables.
    package var runsJobs: Bool {
        guard let thisNode else { return true }
        return hostNode == thisNode
    }

    /// The node id the recorded host names when no known Mac matches it any more, so the picker can say the computer chosen before is
    /// gone. Nil when the recorded host is known, or still young enough that its device record may be on the way.
    package var staleHost: String? { JobHost.staleHost(database, thisNode: thisNode) }

    /// The Macs this Mac knows, this one first, then by name, with the host marked. Every entry has a computer name, so a node id of a
    /// Mac this one does not know is never listed (see `staleHost`).
    package func choices() -> [JobHostChoice] {
        let host = hostNode
        var names: [String: String] = [:]
        for peer in SyncPeerStore(database: database).all() where peer.kind == .mac { names[peer.nodeID] = peer.name }
        for device in (try? database.read { try SyncLog.devices($0) }) ?? [] where device.kind == .mac { names[device.node] = device.name }
        let choices = JobHost.macs(database, thisNode: thisNode).map { node in
            JobHostChoice(node: node, name: node == thisNode ? thisName() : names[node] ?? "Another Mac", isThisMac: node == thisNode, isHost: node == host)
        }
        return choices.sorted { ($0.isThisMac ? 0 : 1, $0.name, $0.node) < ($1.isThisMac ? 0 : 1, $1.name, $1.node) }
    }

    /// Makes `node` the job host on every Mac, once they sync. A node this Mac does not know is refused.
    @discardableResult
    package func setHost(_ node: String) -> Bool {
        guard choices().contains(where: { $0.node == node }) else { return false }
        do {
            try database.write { try JobHost.record($0, node: node) }
            return true
        } catch {
            NSLog("ironpet: cannot record the job host: \(error.localizedDescription)")
            return false
        }
    }
}
