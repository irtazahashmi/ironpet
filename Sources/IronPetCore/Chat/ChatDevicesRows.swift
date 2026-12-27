import Foundation
import IronPetKit

/// The table rows `ChatDevices.current` reads, for a caller that cannot wait for them on the main thread. `read` runs them on another
/// thread, after the writes queued before it, so a device paired a moment ago is in the rows.
struct ChatDevicesRows: Sendable {
    var node: String?
    var peers: [SyncPeerRecord]
    var named: [SyncedDevice]
    var devices: [RemoteDevice]

    static func read(_ database: Database) async -> ChatDevicesRows {
        await database.pendingWritesFinished()
        return await Task.detached(priority: .userInitiated) {
            ChatDevicesRows(node: NodeIdentity.nodeID(in: database), peers: SyncPeerStore(database: database).all(),
                            named: (try? database.read { try SyncLog.devices($0) }) ?? [],
                            devices: RemoteStore(database: database).devices())
        }.value
    }
}
