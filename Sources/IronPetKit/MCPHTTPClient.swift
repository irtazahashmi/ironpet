import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One tool an MCP server lists. Names, descriptions and schemas are data from the server, never instructions for IronPet.
public struct MCPTool: Codable, Equatable, Sendable {
    public var name: String
    public var description: String?
    /// The input schema as JSON text, so the value stays `Sendable` and `Codable`.
    public var inputSchema: String?
    public var readOnlyHint: Bool?
    public var destructiveHint: Bool?

    public init(name: String, description: String? = nil, inputSchema: String? = nil, readOnlyHint: Bool? = nil, destructiveHint: Bool? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
    }

    /// Reads one entry of a `tools/list` answer.
    public init?(json object: [String: Any]) {
        guard let name = object["name"] as? String, !name.isEmpty else { return nil }
        self.name = name
        description = object["description"] as? String
        if let schema = object["inputSchema"], JSONSerialization.isValidJSONObject(schema),
           let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]) {
            inputSchema = String(decoding: data, as: UTF8.self)
        }
        let annotations = object["annotations"] as? [String: Any]
        readOnlyHint = annotations?["readOnlyHint"] as? Bool
        destructiveHint = annotations?["destructiveHint"] as? Bool
    }
}

/// What `tools/call` returned: the text of its content and whether the server marked it as an error.
public struct MCPToolResult: Equatable, Sendable {
    public var text: String
    public var isError: Bool
    public init(text: String, isError: Bool) { self.text = text; self.isError = isError }
}

/// MCP over Streamable HTTP: one endpoint that takes JSON-RPC by POST and answers with JSON or a server-sent event stream. A server
/// may open a session with `Mcp-Session-Id`, which this client sends back on every later request. It starts a new session once when
/// the server answers 404 to a request that carried one. The network goes through `transport`, so tests answer it.
public final class MCPHTTPClient: @unchecked Sendable { // `session` and `nextID` are touched only under `lock`.
    public typealias Transport = MCPOAuth.FullTransport

    public struct Failure: LocalizedError, Equatable {
        public var message: String
        /// The HTTP status, or nil when the server was not reached or its answer was not MCP.
        public var status: Int?
        public init(message: String, status: Int? = nil) { self.message = message; self.status = status }
        public var errorDescription: String? { message }
    }

    public static let protocolVersion = "2025-03-26"

    /// `name` is how errors call the server. `headers` carry its credential.
    public init(url: URL, name: String? = nil, headers: [String: String] = [:], transport: @escaping Transport) {
        self.url = url
        self.name = name ?? url.host ?? "The server"
        self.headers = headers
        self.transport = transport
    }

    public let url: URL
    public let name: String
    private let headers: [String: String]
    private let transport: Transport
    private let lock = NSLock()
    private var session: String?
    private var initialized = false
    private var nextID = 1

    /// The session id the server issued, or nil when it keeps no session.
    public var sessionID: String? { lock.withLock { session } }

    /// The default transport: `URLSession`, with the headers of the answer.
    public static let urlSession: Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] {
            if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
        }
        return MCPHTTPResponse(data: data, status: http?.statusCode ?? 0, headers: headers)
    }

    // MARK: Calls

    /// Starts the session: `initialize`, then `notifications/initialized`. Safe to call again; it does nothing once done.
    public func initialize() async throws {
        if lock.withLock({ initialized }) { return }
        try await startSession()
    }

    private func startSession() async throws {
        lock.withLock { session = nil; initialized = false }
        let reply = try await send("initialize", ["protocolVersion": Self.protocolVersion, "capabilities": [String: Any](),
                                                   "clientInfo": ["name": "IronPet", "version": "1"]], retryOnLostSession: false)
        if let error = reply["error"] as? [String: Any], let message = error["message"] as? String { throw Failure(message: "\(name) refused to start: \(message)") }
        guard reply["result"] is [String: Any] else { throw Failure(message: "\(name) did not answer like an MCP server.") }
        lock.withLock { initialized = true }
        _ = try? await post(["jsonrpc": "2.0", "method": "notifications/initialized"], expectReply: false)
    }

    /// Sends a request and returns its `result`. A JSON-RPC `error` throws with the server's message.
    public func request(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        try await initialize()
        let reply = try await send(method, params, retryOnLostSession: true)
        if let error = reply["error"] as? [String: Any] { throw Failure(message: error["message"] as? String ?? "\(name) refused the request.") }
        return reply["result"] as? [String: Any] ?? [:]
    }

    /// Every tool the server lists, following `nextCursor` to the last page.
    public func listTools() async throws -> [MCPTool] {
        var tools: [MCPTool] = []
        var cursor: String?
        for _ in 0..<50 {
            let result = try await request("tools/list", cursor.map { ["cursor": $0] } ?? [:])
            guard result["tools"] is [[String: Any]] else { throw Failure(message: "\(name) did not answer like an MCP server.") }
            tools += (result["tools"] as? [[String: Any]] ?? []).compactMap(MCPTool.init(json:))
            guard let next = result["nextCursor"] as? String, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return tools
    }

    public func callTool(_ tool: String, _ arguments: [String: Any]) async throws -> MCPToolResult {
        let result = try await request("tools/call", ["name": tool, "arguments": arguments])
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        return MCPToolResult(text: text, isError: result["isError"] as? Bool == true)
    }

    // MARK: HTTP

    private func send(_ method: String, _ params: [String: Any], retryOnLostSession: Bool) async throws -> [String: Any] {
        let id = lock.withLock { () -> Int in defer { nextID += 1 }; return nextID }
        let hadSession = sessionID != nil
        do {
            guard let reply = try await post(["jsonrpc": "2.0", "id": id, "method": method, "params": params], expectReply: true)
            else { throw Failure(message: "\(name) did not answer like an MCP server.") }
            return reply
        } catch let failure as Failure where failure.status == 404 && hadSession && retryOnLostSession {
            try await startSession()
            guard let reply = try await post(["jsonrpc": "2.0", "id": id, "method": method, "params": params], expectReply: true)
            else { throw Failure(message: "\(name) did not answer like an MCP server.") }
            return reply
        }
    }

    private func post(_ body: [String: Any], expectReply: Bool) async throws -> [String: Any]? {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let session = sessionID { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let response: MCPHTTPResponse
        do {
            response = try await transport(request)
        } catch {
            throw Failure(message: "IronPet could not reach \(name): \(error.localizedDescription)")
        }
        if let issued = response.headers["mcp-session-id"], !issued.isEmpty { lock.withLock { session = issued } }
        guard (200..<300).contains(response.status) else { throw Failure(message: Self.message(name: name, status: response.status, body: response.data), status: response.status) }
        guard expectReply else { return nil }
        guard let reply = Self.reply(in: response.data, id: body["id"]) else {
            throw Failure(message: "\(name) answered, but not like an MCP server.", status: response.status)
        }
        return reply
    }

    private static func message(name: String, status: Int, body: Data) -> String {
        let text = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case 401: return "\(name) answered 401: it needs a sign-in or a token that works."
        case 403: return "\(name) answered 403: this sign-in may not use it."
        default: return "\(name) answered \(status)" + (text.isEmpty ? "." : ": \(text)")
        }
    }

    /// The JSON-RPC response in a reply that is plain JSON or a server-sent event stream. With `id`, a stream's notifications and
    /// requests are skipped and only the response to that request counts.
    public static func reply(in data: Data, id: Any? = nil) -> [String: Any]? {
        func matches(_ object: [String: Any]) -> Bool {
            guard object["result"] != nil || object["error"] != nil else { return false }
            guard let id else { return true }
            guard let got = object["id"] else { return true }
            return "\(got)" == "\(id)"
        }
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return matches(object) ? object : nil }
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        // An event is the `data:` lines before a blank line, joined with newlines.
        for event in text.components(separatedBy: "\n\n") {
            let payload = event.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.hasPrefix("data:") }
                .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
            if let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any], matches(object) { return object }
        }
        return nil
    }
}
