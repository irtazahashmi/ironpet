import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A connected or connectable app, as Composio's `COMPOSIO_MANAGE_CONNECTIONS` tool reports it.
public struct ComposioApp: Codable, Equatable, Identifiable, Sendable {
    public var id: String { slug }
    public var slug: String
    public var name: String
    public var connected: Bool
    /// Where the user approves the connection, when Composio gave a link for an app that is not connected.
    public var connectURL: URL?

    public init(slug: String, name: String, connected: Bool, connectURL: URL? = nil) {
        self.slug = slug
        self.name = name
        self.connected = connected
        self.connectURL = connectURL
    }
}

/// The small part of MCP over HTTP that Settings needs: call one Composio tool and read its text. The agents talk to Composio
/// themselves; this exists to list connected apps and to ask for a connect link outside a chat. The network goes through `transport`.
public struct ComposioMCPClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    public struct Failure: LocalizedError, Equatable {
        public var message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public init(url: URL = ComposioOAuth.mcpURL, headers: [String: String], transport: @escaping Transport) {
        self.url = url
        self.headers = headers
        self.transport = transport
    }

    public var url: URL
    public var headers: [String: String]
    public var transport: Transport

    /// Calls `tool` and returns the text of its result. Composio's free plan has a monthly limit; its error text is passed on as is.
    public func call(_ tool: String, _ arguments: [String: Any]) async throws -> String {
        try await initialize()
        let reply = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": tool, "arguments": arguments]])
        if let error = reply["error"] as? [String: Any] { throw Failure(message: error["message"] as? String ?? "Composio refused the request.") }
        let result = reply["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        if result["isError"] as? Bool == true { throw Failure(message: text.isEmpty ? "Composio could not run \(tool)." : text) }
        return text
    }

    /// The apps IronPet lists in Settings. `COMPOSIO_MANAGE_CONNECTIONS` takes explicit toolkit slugs and has no "list all" form,
    /// so the list is these popular apps. An app outside it connects through a chat, where the agent shows the link.
    public static let catalog: [(slug: String, name: String)] = [
        ("gmail", "Gmail"), ("googlecalendar", "Google Calendar"), ("googledrive", "Google Drive"), ("slack", "Slack"),
        ("github", "GitHub"), ("notion", "Notion"), ("linear", "Linear"), ("outlook", "Outlook"), ("googlesheets", "Google Sheets"),
        ("jira", "Jira"), ("asana", "Asana"), ("discord", "Discord"),
    ]

    /// One row per requested app, in the order asked. An app is connected unless Composio answered it with a link to approve it or a
    /// status other than active. Composio starts an approval for each app that is missing, so its link comes back in the same
    /// answer and is kept for the Connect button.
    public static func apps(in text: String, requested: [(slug: String, name: String)]) -> [ComposioApp] {
        guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let results = ((object["data"] as? [String: Any]) ?? object)["results"]
        var byName: [String: [String: Any]] = [:]
        if let dictionary = results as? [String: Any] {
            for (key, value) in dictionary { if let entry = value as? [String: Any] { byName[key.lowercased()] = entry } }
        } else if let list = results as? [[String: Any]] {
            for entry in list { if let key = (entry["toolkit"] ?? entry["toolkit_slug"] ?? entry["app"]) as? String { byName[key.lowercased()] = entry } }
        }
        return requested.map { app in
            let entry = byName[app.slug]
            let link = ["redirect_url", "redirectUrl", "connect_url"].compactMap { entry?[$0] as? String }.compactMap(URL.init(string:)).first
            let status = ((entry?["status"] ?? entry?["connection_status"]) as? String)?.lowercased()
            let connected = entry != nil && link == nil && (status == nil || status == "active" || status == "connected")
            return ComposioApp(slug: app.slug, name: app.name, connected: connected, connectURL: connected ? nil : link)
        }
    }

    private func initialize() async throws {
        let (data, status) = try await transport(makeRequest(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                                              "params": ["protocolVersion": "2025-03-26", "capabilities": [String: Any](),
                                                                         "clientInfo": ["name": "IronPet", "version": "1"]]]))
        guard (200..<300).contains(status) else { throw Failure(message: Self.message(status: status, body: data)) }
        _ = try? await transport(makeRequest(["jsonrpc": "2.0", "method": "notifications/initialized"]))
    }

    private func post(_ body: [String: Any]) async throws -> [String: Any] {
        let (data, status) = try await transport(makeRequest(body))
        guard (200..<300).contains(status) else { throw Failure(message: Self.message(status: status, body: data)) }
        guard let reply = Self.reply(in: data) else { throw Failure(message: "Composio sent an answer IronPet could not read.") }
        return reply
    }

    // Composio's server keeps no session between calls, so each request stands alone.
    private func makeRequest(_ body: [String: Any]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// The JSON-RPC message in a reply that is plain JSON or a server-sent event stream.
    public static func reply(in data: Data) -> [String: Any]? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return object }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n") where line.hasPrefix("data:") {
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any], object["result"] != nil || object["error"] != nil {
                return object
            }
        }
        return nil
    }

    private static func message(status: Int, body: Data) -> String {
        let text = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return status == 401 ? "Composio no longer accepts this sign-in. Sign in again." : "Composio answered \(status)" + (text.isEmpty ? "." : ": \(text)")
    }
}
