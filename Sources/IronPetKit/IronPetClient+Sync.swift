import Foundation

/// The change log exchange with the Mac, for the standalone phone's sync. A phone in remote mode keeps no log and never calls these.
extension IronPetClient {
    /// One page of the changes the Mac has past `vector`. Ask again with the page's `vector` while `more` is true; a request cut off on
    /// the way is asked again with the vector of the last page that arrived. `limit` nil lets the Mac choose (200, at most 1000).
    /// `stream` other than `records` is named in the request; a Mac before sync step 4 ignores it and answers a page of no stream.
    public func syncChanges(since vector: SyncVector, limit: Int? = nil, stream: SyncStream = .records) async throws -> SyncPage {
        var body: [String: Any] = ["vector": vector]
        if let limit { body["limit"] = limit }
        if stream != .records { body["stream"] = stream.rawValue }
        let data = try JSONSerialization.data(withJSONObject: body)
        return try decode(SyncPage.self, from: try await perform(request("POST", APIPath.syncChanges, body: data, headers: nodeHeaders)))
    }

    /// Sends changes the Mac lacks. `push.since` is the `have` vector the Mac last sent. The Mac answers 409 when the batch would leave
    /// a gap in its log, and then the phone asks for its vector again.
    public func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        let data = try WireJSON.makeEncoder().encode(push)
        return try decode(SyncPushResult.self, from: try await perform(request("POST", APIPath.syncPush, body: data, headers: nodeHeaders)))
    }

    /// The header that names the calling node. The Mac records the node of a device paired before node ids were exchanged from it.
    public static let nodeHeader = "X-IronPet-Node"

    private var nodeHeaders: [String: String] { node.map { [Self.nodeHeader: $0] } ?? [:] }
}
