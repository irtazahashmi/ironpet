import Foundation
import IronPetKit

/// Which Mac the phone talks to for one dashboard: the Mac that runs it (`RemoteDashboard.host`), whichever Mac the phone chats with.
/// The phone connects to the host directly, as `SessionChats` does for a chat session on another Mac, and never asks a second Mac to
/// pass a call on.
enum DashboardHostRoute: Equatable {
    /// The phone is paired with the host: view, taps, answers and approvals go to it.
    case direct(PairedDevice)
    /// The dashboard has a host the phone is not paired with. The saved view shows read-only, "Runs on <name>, not reachable".
    case notPaired(hostName: String?)
    /// The dashboard has no host (a Mac older than hosts), so it is read the way it was before: from the saved copy.
    case unknown

    /// Pairings can share a node id: a server that moved to a new computer keeps its id, and the phone still holds the old pairing.
    /// `current` is the `deviceID` of the pairing the phone uses now. It wins among the pairings of the host, else the last one does.
    static func resolve(host: String?, hostName: String?, pairings: [PairedDevice], current: String? = nil) -> DashboardHostRoute {
        guard let host else { return .unknown }
        let matching = pairings.filter { $0.nodeID == host }
        if let pairing = matching.first(where: { $0.deviceID == current }) ?? matching.last { return .direct(pairing) }
        return .notPaired(hostName: hostName)
    }

    /// The name for "Runs on <name>": the pairing's own name, else the one the dashboard's record gave.
    var hostName: String? {
        switch self {
        case .direct(let pairing): return pairing.displayName
        case .notPaired(let name): return name
        case .unknown: return nil
        }
    }

    var client: IronPetClient? {
        guard case .direct(let pairing) = self else { return nil }
        return IronPetClient(endpoint: pairing.endpoint, token: pairing.token)
    }
}
