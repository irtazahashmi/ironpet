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
    /// The connected account Composio reports for the app, such as an email, when it returns one.
    public var account: String?
    /// Every active account of the app. An app can have several, and Disconnect removes each by its id.
    public var accounts: [Account]

    public struct Account: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        /// The email or name Composio shows for the account, or nil when it reports none.
        public var label: String?
        public init(id: String, label: String? = nil) { self.id = id; self.label = label }
    }

    public init(slug: String, name: String, connected: Bool, connectURL: URL? = nil, account: String? = nil, accounts: [Account] = []) {
        self.account = account
        self.slug = slug
        self.name = name
        self.connected = connected
        self.connectURL = connectURL
        self.accounts = accounts
    }

    private enum CodingKeys: String, CodingKey { case slug, name, connected, connectURL, account, accounts }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(slug: try values.decode(String.self, forKey: .slug), name: try values.decode(String.self, forKey: .name),
                  connected: try values.decode(Bool.self, forKey: .connected), connectURL: try values.decodeIfPresent(URL.self, forKey: .connectURL),
                  account: try values.decodeIfPresent(String.self, forKey: .account),
                  accounts: try values.decodeIfPresent([Account].self, forKey: .accounts) ?? [])
    }
}

/// The small part of MCP over HTTP that Settings needs: call one Composio tool and read its text. ironpet's MCP server
/// passes the agents' Composio calls on through `request`; `call` lists connected apps and asks for a connect link outside a chat. The network goes through `transport`.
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

    /// Sends one JSON-RPC request (`tools/list`, `tools/call`) and returns the whole reply, `result` or `error` included. ironpet's own
    /// MCP server uses it to pass an agent's Composio calls on with the credential it holds.
    public func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        try await initialize()
        return try await post(["jsonrpc": "2.0", "id": 2, "method": method, "params": params])
    }

    /// The apps IronPet lists in Settings. `COMPOSIO_MANAGE_CONNECTIONS` takes explicit toolkit slugs and has no "list all" form,
    /// so the list is these popular apps. An app outside it connects through a chat, where the agent shows the link.
    public static let catalog: [(slug: String, name: String)] = [
        ("gmail", "Gmail"), ("googlecalendar", "Google Calendar"), ("googledrive", "Google Drive"), ("slack", "Slack"),
        ("github", "GitHub"), ("notion", "Notion"), ("linear", "Linear"), ("outlook", "Outlook"), ("googlesheets", "Google Sheets"),
        ("jira", "Jira"), ("asana", "Asana"), ("discord", "Discord"),
    ]

    /// The error in the text of a tool answer that was not marked as an error, such as `{"error":"..."}` or `{"successful":false}`.
    /// Composio documents no remove answer, so any answer without one counts as done.
    public static func failure(in text: String) -> String? {
        guard let data = text.data(using: .utf8), var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        while object["error"] == nil, object["successful"] == nil, let inner = object["data"] as? [String: Any] { object = inner }
        if let message = object["error"] as? String, !message.isEmpty { return message }
        if let nested = (object["error"] as? [String: Any])?["message"] as? String { return nested }
        if object["successful"] as? Bool == false { return "Composio could not remove the connection." }
        return nil
    }

    /// The `toolkits` argument of `COMPOSIO_MANAGE_CONNECTIONS`. The tool takes objects, `additionalProperties` is false, and "add" is
    /// the default action and always creates a new sign-in link, so every call names its action.
    public static func toolkits(_ slugs: [String], action: String, accountID: String? = nil) -> [[String: Any]] {
        slugs.map { slug in
            var item: [String: Any] = ["name": slug, "action": action]
            if let accountID { item["account_id"] = accountID }
            return item
        }
    }

    /// What `COMPOSIO_MANAGE_CONNECTIONS` said: one row per requested app, in the order asked, and the account label when the
    /// answer names one.
    public struct Connections: Equatable, Sendable {
        public var apps: [ComposioApp]
        public var account: String?
    }

    /// Reads the answer of `COMPOSIO_MANAGE_CONNECTIONS`. Composio documents no schema for it, so this accepts the shapes it has been
    /// seen to send: `results` as an object keyed by toolkit or as a list, inside `data` or at the top. An app is connected when
    /// its entry says so (`has_active_connection`, an active status, an active connected account). An entry with only a link to
    /// approve it is not connected. Throws when the answer has no `results`, so a shape this code does not know
    /// shows as an error instead of every app as not connected.
    public static func connections(in text: String, requested: [(slug: String, name: String)]) throws -> Connections {
        let unreadable = Failure(message: "IronPet could not read which apps are connected. Press Refresh to try again.")
        guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw unreadable }
        var root = object
        while root["results"] == nil, root["toolkit"] == nil, let inner = root["data"] as? [String: Any] { root = inner }
        var byName: [String: [String: Any]] = [:]
        // A list answer for one app can be the entry itself, `{"toolkit":"gmail","status":"active","accounts":[...]}`.
        if root["results"] == nil, let name = root["toolkit"] as? String { byName[name.lowercased()] = root; root["results"] = [String: Any]() }
        if let dictionary = root["results"] as? [String: Any] {
            for (key, value) in dictionary { if let entry = value as? [String: Any] { byName[(entry["toolkit"] as? String ?? key).lowercased()] = entry } }
        } else if let list = root["results"] as? [[String: Any]] {
            for entry in list {
                let name = ["toolkit", "toolkit_slug", "slug", "app", "name"].compactMap { entry[$0] as? String }.first
                    ?? ((entry["toolkit"] as? [String: Any])?["slug"] as? String)
                if let name { byName[name.lowercased()] = entry }
            }
        }
        // A "list" answer names only the apps that have accounts, so an empty `results` means nothing is connected. An answer with
        // no `results` at all is one this code does not know.
        guard root["results"] != nil else { throw unreadable }
        let apps = requested.map { app -> ComposioApp in
            guard let entry = byName[app.slug] else { return ComposioApp(slug: app.slug, name: app.name, connected: false) }
            let link = ["redirect_url", "redirectUrl", "connect_url"].compactMap { entry[$0] as? String }.compactMap(URL.init(string:)).first
            let connected = isConnected(entry, hasLink: link != nil)
            let accounts = connected ? activeAccounts(in: entry) : []
            return ComposioApp(slug: app.slug, name: app.name, connected: connected, connectURL: connected ? nil : link,
                               account: connected ? label(of: entry) : nil, accounts: accounts)
        }
        return Connections(apps: apps, account: userLabel(of: root))
    }

    private static func isConnected(_ entry: [String: Any], hasLink: Bool) -> Bool {
        if let flag = (entry["has_active_connection"] ?? entry["connected"] ?? entry["is_connected"]) as? Bool { return flag }
        let accounts = (entry["connected_accounts"] ?? entry["accounts"]) as? [[String: Any]]
        if let accounts, accounts.contains(where: { isActive($0["status"]) }) { return true }
        // `status:"initiated"` with `accounts:[]` is an app with no connection. An empty list never counts as connected.
        if let accounts, accounts.isEmpty { return false }
        if let status = (entry["status"] ?? entry["connection_status"]) as? String { return isActive(status) }
        if let account = entry["connected_account"] as? [String: Any] { return account["status"] == nil || isActive(account["status"]) }
        return !hasLink && accounts == nil
    }

    /// The active accounts of a list entry, each with its id and the email under `user_info`.
    private static func activeAccounts(in entry: [String: Any]) -> [ComposioApp.Account] {
        let list = (entry["connected_accounts"] ?? entry["accounts"]) as? [[String: Any]] ?? []
        return list.compactMap { account in
            guard isActive(account["status"]), let id = (account["id"] ?? account["account_id"]) as? String else { return nil }
            return ComposioApp.Account(id: id, label: label(of: account))
        }
    }

    private static func isActive(_ status: Any?) -> Bool {
        guard let status = (status as? String)?.lowercased() else { return false }
        return status == "active" || status == "connected"
    }

    /// The signed-in user's name or email in the whole answer, from `current_user_info`, `user` or `account`.
    private static func userLabel(of root: [String: Any]) -> String? {
        if let text = (root["current_user_info"] ?? root["user_email"] ?? root["email"]) as? String, !text.isEmpty { return text }
        for key in ["current_user_info", "user", "account"] {
            if let inner = root[key] as? [String: Any], let found = label(of: inner) ?? (inner["name"] as? String) { return found }
        }
        return nil
    }

    /// The account name or email in an entry: `current_user_info`, `user`, `account` or a connected account.
    private static func label(of object: [String: Any]) -> String? {
        var holders: [[String: Any]] = [object]
        for key in ["current_user_info", "user", "account", "connected_account", "user_info"] { if let inner = object[key] as? [String: Any] { holders.append(inner) } }
        if let first = ((object["connected_accounts"] ?? object["accounts"]) as? [[String: Any]])?.first(where: { isActive($0["status"]) }) {
            holders.append(first)
            if let info = first["user_info"] as? [String: Any] { holders.append(info) }
        }
        for holder in holders {
            for key in ["email", "account_email", "displayName", "display_name", "alias", "word_id", "user_email"] {
                if let value = (holder[key] as? String)?.trimmingCharacters(in: .whitespaces), !value.isEmpty { return value }
            }
        }
        return (object["current_user_info"] as? String) ?? (object["user_email"] as? String)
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
