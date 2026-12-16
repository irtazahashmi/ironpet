import Foundation
import HTTPTypes
import IronPetCore
import NIOCore

/// The request a route sees. The connection reads the whole body before the route runs, within the limit of the route.
struct Request: Sendable {
    var head: HTTPTypes.HTTPRequest
    var uri: URI
    var body: RequestBody

    var method: HTTPTypes.HTTPRequest.Method { head.method }
    var headers: HTTPFields { head.headerFields }

    init(method: HTTPTypes.HTTPRequest.Method, target: String, headers: HTTPFields, body: RequestBody = .init()) {
        head = HTTPTypes.HTTPRequest(method: method, scheme: nil, authority: nil, path: target, headerFields: headers)
        uri = URI(target)
        self.body = body
    }
}

/// A request target split into its path and query.
struct URI: Sendable {
    let string: String
    let path: String
    let query: String?

    init(_ string: String) {
        self.string = string
        let end = string.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? string.endIndex
        path = String(string[..<end])
        if end < string.endIndex, string[end] == "?" {
            let rest = string[string.index(after: end)...]
            query = String(rest.prefix { $0 != "#" })
        } else {
            query = nil
        }
    }

    var queryParameters: QueryParameters { QueryParameters(query ?? "") }
}

/// The `key=value` pairs of a query, percent-decoded, in the order they were sent.
struct QueryParameters: Sequence, Sendable {
    private let pairs: [(key: Substring, value: Substring)]

    init(_ query: String) {
        pairs = query.split(separator: "&", omittingEmptySubsequences: true).map { part in
            let split = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = Substring((split[0].removingPercentEncoding) ?? String(split[0]))
            let value = split.count > 1 ? Substring(split[1].removingPercentEncoding ?? String(split[1])) : ""
            return (key, value)
        }
    }

    /// The first value of `key`.
    subscript(_ key: String) -> Substring? { pairs.first { $0.key == key }?.value }

    func makeIterator() -> IndexingIterator<[(key: Substring, value: Substring)]> { pairs.makeIterator() }
}

/// A request body held in memory. `collect` returns it, or throws 413 when it is over the limit.
struct RequestBody: Sendable {
    var buffer: ByteBuffer
    /// The body was larger than the route allows, so the connection kept none of it.
    var exceeded: Bool

    init(buffer: ByteBuffer = ByteBuffer(), exceeded: Bool = false) {
        self.buffer = buffer
        self.exceeded = exceeded
    }

    func collect(upTo limit: Int) async throws -> ByteBuffer {
        if exceeded || buffer.readableBytes > limit { throw HTTPResponseError(status: .contentTooLarge) }
        return buffer
    }
}

struct ResponseBody: Sendable {
    var buffer: ByteBuffer

    init() { buffer = ByteBuffer() }
    init(byteBuffer: ByteBuffer) { buffer = byteBuffer }

    var contentLength: Int? { buffer.readableBytes }
}

struct Response: Sendable {
    var status: HTTPResponse.Status
    var headers: HTTPFields
    var body: ResponseBody

    init(status: HTTPResponse.Status, headers: HTTPFields = [:], body: ResponseBody = .init()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Thrown by the server itself or a route to answer with a bare status. The gate turns it into the JSON error shape.
struct HTTPResponseError: Error, Sendable {
    var status: HTTPResponse.Status
}

/// What each request carries through the router: the device the token named, once the gate has checked it.
struct RemoteContext: Sendable {
    var device: RemoteDevice?
    /// The request came in from this machine's loopback address and carries no forwarded origin, so it did not pass through a front such as
    /// `tailscale serve` or arrive over the network. False when unknown.
    var local = false
    /// The path of the route that matched, with its parameters as `:name`. Nil when no route matched.
    var endpointPath: String?
    var parameters = Parameters()
    /// Request bodies are capped at 1 MiB unless the route takes uploads.
    var maxUploadSize: Int { RemoteServer.maxBody }
}

struct Parameters: Sendable {
    var values: [String: String] = [:]
    func get(_ name: String) -> String? { values[name] }
}
