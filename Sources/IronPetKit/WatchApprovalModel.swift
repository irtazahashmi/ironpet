import Foundation
#if canImport(Combine)
import Combine
#endif

/// Sends an approval decision to the Mac (`POST /v1/chat/approvals/<id>`), the same call the iPhone makes.
public protocol WatchApprovalClient: Sendable {
    func decide(approval id: String, allow: Bool, always: Bool, agentId: String?) async throws
}

extension IronPetClient: WatchApprovalClient {}

#if canImport(Combine)
/// Holds pending approvals on the watch and sends Approve or Reject decisions through the Mac's approval API.
@MainActor
public final class WatchApprovalModel: ObservableObject {
    @Published public private(set) var pending: [RemoteApproval] = []
    @Published public private(set) var busyIDs: Set<String> = []
    @Published public private(set) var lastError: String?

    private let client: any WatchApprovalClient

    public init(client: any WatchApprovalClient, pending: [RemoteApproval] = []) {
        self.client = client
        self.pending = pending
    }

    public var current: RemoteApproval? { pending.first }

    public func update(_ approvals: [RemoteApproval]) {
        pending = approvals
    }

    public func approve(_ approval: RemoteApproval, agentId: String? = nil) async {
        await decide(approval, allow: true, agentId: agentId)
    }

    public func reject(_ approval: RemoteApproval, agentId: String? = nil) async {
        await decide(approval, allow: false, agentId: agentId)
    }

    private func decide(_ approval: RemoteApproval, allow: Bool, agentId: String?) async {
        guard busyIDs.insert(approval.id).inserted else { return }
        defer { busyIDs.remove(approval.id) }
        lastError = nil
        do {
            try await client.decide(approval: approval.id, allow: allow, always: false, agentId: agentId ?? approval.agentId)
            pending.removeAll { $0.id == approval.id }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
#endif
