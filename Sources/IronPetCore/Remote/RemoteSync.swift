import Foundation
import IronPetKit

/// The change log exchange routes, as calls on `IronPetAPI.sync`. Any paired device may call them; the phone's sync uses them in
/// standalone mode only.
@MainActor
package struct RemoteSync {
    package init(api: IronPetAPI) { self.api = api }

    package let api: IronPetAPI

    private var sync: SyncAPI {
        get throws {
            guard let sync = api.sync else { throw APIError.unavailable("sync is not available") }
            return sync
        }
    }

    /// `{"vector": {node: sequence}, "limit": n, "stream": "chats"}`. A missing vector is the empty one: everything. A missing
    /// stream is `records`. `peerTokenMissing` is asked only for a `chats` page, and its answer goes on that page
    /// (`SyncPage.peerTokenMissing`), so a `records` page never reads the Keychain.
    package func changes(_ body: [String: Any], peerTokenMissing: () -> Bool = { false }) throws -> [String: Any] {
        let vector = try Self.vector(body["vector"], name: "vector")
        let stream = try Self.stream(body["stream"])
        let limit: Int?
        switch body["limit"] {
        case nil, is NSNull: limit = nil
        case let number as NSNumber where Self.isInteger(number) && number.intValue > 0: limit = number.intValue
        default: throw RemoteFailure.invalid("limit must be a whole number above 0")
        }
        var page = try sync.changes(since: vector, limit: limit, stream: stream)
        if stream == .chats, peerTokenMissing() { page.peerTokenMissing = true }
        return RemoteWire.object(page)
    }

    /// A `SyncPush` as JSON: `{"since": vector, "changes": [...], "stream": "chats"}`, `since` and `changes` required.
    package func push(_ body: [String: Any]) throws -> [String: Any] {
        guard body["changes"] is [Any] else { throw RemoteFailure.invalid("changes must be a list") }
        // `since` is required: without it the Mac could not tell a batch that starts past what it has.
        guard body["since"] is [String: Any] else { throw RemoteFailure.invalid("since must be the vector the Mac last sent") }
        let since = try Self.vector(body["since"], name: "since")
        let stream = try Self.stream(body["stream"])
        var push: SyncPush
        do {
            let data = try JSONSerialization.data(withJSONObject: ["since": since, "changes": body["changes"] ?? []])
            push = try WireJSON.makeDecoder().decode(SyncPush.self, from: data)
        } catch {
            throw RemoteFailure.invalid("changes must be change log entries")
        }
        push.stream = stream == .records ? nil : stream
        return RemoteWire.object(try sync.push(push))
    }

    private static func stream(_ value: Any?) throws -> SyncStream {
        switch value {
        case nil, is NSNull: return .records
        case let name as String:
            guard let stream = SyncStream(rawValue: name) else { throw RemoteFailure.invalid("stream must be records or chats") }
            return stream
        default: throw RemoteFailure.invalid("stream must be records or chats")
        }
    }

    private static func vector(_ value: Any?, name: String) throws -> SyncVector {
        switch value {
        case nil, is NSNull: return [:]
        case let object as [String: Any]:
            return try object.mapValues { value in
                guard let number = value as? NSNumber, isInteger(number) else { throw RemoteFailure.invalid("\(name) maps node ids to whole numbers") }
                return number.int64Value
            }
        default: throw RemoteFailure.invalid("\(name) must be an object of node ids and sequences")
        }
    }

    /// A JSON number with no fraction. A boolean is not one, though `JSONSerialization` hands both over as `NSNumber`.
    private static func isInteger(_ number: NSNumber) -> Bool {
        guard !number.isJSONBoolean else { return false }
        return number.doubleValue == number.doubleValue.rounded() && abs(number.doubleValue) < 9e15
    }
}
