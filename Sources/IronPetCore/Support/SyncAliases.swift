import IronPetKit

// The database, the node identity and the change log moved to IronPetKit so the standalone iPhone uses them too. These names keep the
// core's files and the app's, which reach them through IronPetCore, compiling without an import of IronPetKit each.
package typealias Database = IronPetKit.Database
package typealias NodeIdentity = IronPetKit.NodeIdentity
package typealias AgentID = IronPetKit.AgentID
package typealias Provenance = IronPetKit.Provenance
package typealias SyncLog = IronPetKit.SyncLog
package typealias SyncLogWriter = IronPetKit.SyncLogWriter
package typealias SyncPeerStore = IronPetKit.SyncPeerStore
package typealias SyncPeerRecord = IronPetKit.SyncPeerRecord
package typealias SyncPeerKind = IronPetKit.SyncPeerKind
package typealias SyncPeerDirection = IronPetKit.SyncPeerDirection
package typealias SyncPeerState = IronPetKit.SyncPeerState
