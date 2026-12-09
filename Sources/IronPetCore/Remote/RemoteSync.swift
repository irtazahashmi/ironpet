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
    package func push(_ body: [String: Any], from node: String? = nil) throws -> [String: Any] {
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
        return RemoteWire.object(try sync.push(push, from: node))
    }

    // MARK: Meeting audio (sync step 7c)

    private var audio: MacMeetingAudio { api.meetings.audio }

    /// A slice of a meeting's audio: `offset` and `length` in bytes, from the query. Not found when this Mac has no audio for it.
    package func audioSlice(ref: String, query: [String: [String]]) async throws -> MeetingAudioSlice {
        let offset = try Self.number(query["offset"]?.first, name: "offset", default: 0)
        let length = try Self.number(query["length"]?.first, name: "length", default: Int64(MeetingAudioSync.sliceBytes))
        guard length > 0 else { throw RemoteFailure.invalid("length must be above 0") }
        guard let slice = try await audio.slice(ref: ref, offset: offset, length: Int(min(length, Int64(MeetingAudioSync.sliceBytes)))) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "this Mac has no audio for that meeting")
        }
        return slice
    }

    /// What this Mac holds of a meeting's audio. Not found when its records have not synced here yet.
    package func audioState(ref: String) throws -> [String: Any] {
        guard let progress = audio.progress(ref: ref) else { throw RemoteFailure(status: 404, code: "not_found", message: "this Mac does not know that meeting") }
        return RemoteWire.object(progress)
    }

    /// Takes the slice at `offset` of a file of `total` bytes. A slice past what is stored fails with `conflict`, and the sender asks
    /// for the state again.
    package func receiveAudio(ref: String, query: [String: [String]], data: Data) throws -> [String: Any] {
        let offset = try Self.number(query["offset"]?.first, name: "offset", default: 0)
        let total = try Self.number(query["total"]?.first, name: "total", default: -1)
        do {
            guard let progress = try audio.receive(ref: ref, offset: offset, total: total, data: data) else {
                throw RemoteFailure(status: 404, code: "not_found", message: "this Mac does not know that meeting")
            }
            return RemoteWire.object(progress)
        } catch let failure as MeetingAudioFailure {
            switch failure {
            case .gap: throw RemoteFailure(status: 409, code: "conflict", message: failure.localizedDescription)
            case .tooLarge, .invalid: throw RemoteFailure.invalid(failure.localizedDescription)
            }
        }
    }

    private static func number(_ text: String?, name: String, default fallback: Int64) throws -> Int64 {
        guard let text else { return fallback }
        guard let value = Int64(text), value >= 0 else { throw RemoteFailure.invalid("\(name) must be a whole number of bytes") }
        return value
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
