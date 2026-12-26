import Foundation
import IronPetKit

/// One MCP server the user connected, as `~/.ironpet/connections.json` records it. The record holds no secret: tokens, a header value
/// and environment values live in the secret store under `ConnectionSecrets`.
package struct Connection: Codable, Equatable, Identifiable, Sendable {
    package enum Route: String, Codable, Sendable { case direct, composio, custom }
    package enum Auth: String, Codable, Sendable { case oauth, token, header, none }

    /// A UUID string, so it stays unique across the user's devices.
    package var id: String
    /// The catalogue slug of a direct app, nil for a custom server.
    package var app: String?
    package var name: String
    package var route: Route
    /// The MCP endpoint of a direct or custom server.
    package var url: URL?
    /// A custom local command and its arguments.
    package var command: String?
    package var arguments: [String]
    /// The names of the environment values kept in the secret store. The values are never in this file.
    package var environmentNames: [String]
    package var auth: Auth
    /// The header a `.header` connection sends. Its value is in the secret store.
    package var headerName: String?
    package var enabled: Bool
    /// True when the connection only works on this device, which is so for a local command.
    package var deviceLocal: Bool
    /// The tools the user chose to run without asking again.
    package var allowedTools: [String]
    package var created: Date

    package init(id: String = UUID().uuidString, app: String? = nil, name: String, route: Route, url: URL? = nil, command: String? = nil,
                 arguments: [String] = [], environmentNames: [String] = [], auth: Auth, headerName: String? = nil, enabled: Bool = true,
                 allowedTools: [String] = [], created: Date = Date()) {
        self.id = id
        self.app = app
        self.name = name
        self.route = route
        self.url = url
        self.command = command
        self.arguments = arguments
        self.environmentNames = environmentNames
        self.auth = auth
        self.headerName = headerName
        self.enabled = enabled
        self.deviceLocal = command != nil
        self.allowedTools = allowedTools
        self.created = created
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        app = try values.decodeIfPresent(String.self, forKey: .app)
        name = try values.decode(String.self, forKey: .name)
        route = try values.decode(Route.self, forKey: .route)
        url = try values.decodeIfPresent(URL.self, forKey: .url)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        arguments = try values.decodeIfPresent([String].self, forKey: .arguments) ?? []
        environmentNames = try values.decodeIfPresent([String].self, forKey: .environmentNames) ?? []
        auth = try values.decode(Auth.self, forKey: .auth)
        headerName = try values.decodeIfPresent(String.self, forKey: .headerName)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        deviceLocal = try values.decodeIfPresent(Bool.self, forKey: .deviceLocal) ?? (command != nil)
        allowedTools = try values.decodeIfPresent([String].self, forKey: .allowedTools) ?? []
        created = try values.decodeIfPresent(Date.self, forKey: .created) ?? Date(timeIntervalSince1970: 0)
    }
}

/// What a connection keeps in the secret store, as one JSON item (service `ironpet.connections`, account = connection id).
package struct ConnectionSecret: Codable, Equatable, Sendable {
    package var accessToken: String?
    package var refreshToken: String?
    package var expiresAt: Date?
    package var clientID: String?
    package var tokenEndpoint: URL?
    package var revocationEndpoint: URL?
    /// A bearer token, or the value of a custom header.
    package var value: String?
    /// The environment values of a local command.
    package var environment: [String: String]

    package init(accessToken: String? = nil, refreshToken: String? = nil, expiresAt: Date? = nil, clientID: String? = nil,
                 tokenEndpoint: URL? = nil, revocationEndpoint: URL? = nil, value: String? = nil, environment: [String: String] = [:]) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.clientID = clientID
        self.tokenEndpoint = tokenEndpoint
        self.revocationEndpoint = revocationEndpoint
        self.value = value
        self.environment = environment
    }

    /// True when the access token has expired or will within `leeway` seconds.
    package func needsRenewal(now: Date, leeway: TimeInterval = 120) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) < leeway
    }
}

/// The secret-store side of `Connection`. Reads return nil in `--test-mode`, so a test never waits on a Keychain dialog.
package struct ConnectionSecrets: Sendable {
    package static let service = "ironpet.connections"

    package init(store: SecretStore) { self.store = store }

    package var store: SecretStore

    package func load(_ id: String) -> ConnectionSecret? {
        if CommandLine.arguments.contains("--test-mode") { return nil }
        guard let data = try? store.get(service: Self.service, account: id) else { return nil }
        return try? Self.decoder.decode(ConnectionSecret.self, from: data)
    }

    @discardableResult
    package func save(_ secret: ConnectionSecret, for id: String) -> Bool {
        guard let data = try? Self.encoder.encode(secret) else { return false }
        do { try store.set(data, service: Self.service, account: id); return true } catch { return false }
    }

    package func delete(_ id: String) { try? store.delete(service: Self.service, account: id) }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}

/// `~/.ironpet/connections.json`: the records, written atomically with file mode 0600. With a nil `file` the records live in memory,
/// which is what tests and previews use.
package final class ConnectionStore: @unchecked Sendable { // `cached` is touched only under `lock`.
    package static let fileName = "connections.json"

    package init(file: URL? = nil) { self.file = file }

    package static func standard() -> ConnectionStore { ConnectionStore(file: Paths.root.appendingPathComponent(fileName)) }

    private let file: URL?
    private let lock = NSLock()
    private var cached: [Connection]?

    package func load() -> [Connection] {
        lock.withLock {
            if let cached { return cached }
            var list: [Connection] = []
            if let file, let data = try? Data(contentsOf: file) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                // A record this version cannot read is skipped, not fatal, so one bad entry does not hide the others.
                struct Root: Decodable { var connections: [Lossy] }
                struct Lossy: Decodable {
                    var value: Connection?
                    init(from decoder: Decoder) throws { value = try? Connection(from: decoder) }
                }
                list = ((try? decoder.decode(Root.self, from: data))?.connections ?? []).compactMap(\.value)
            }
            cached = list
            return list
        }
    }

    @discardableResult
    package func save(_ list: [Connection]) -> Bool {
        lock.withLock {
            cached = list
            guard let file else { return true }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            struct Root: Encodable { var version = 1; var connections: [Connection] }
            guard let data = try? encoder.encode(Root(connections: list)) else { return false }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                #if os(Windows)
                // Windows has no mode bits, and `replaceItemAt` is not implemented there. The other stores write the same way.
                try data.write(to: file, options: .atomic)
                #else
                // The temporary file is created with mode 0600 and then renamed over the old one, so the data is never readable by
                // others. `replaceItemAt` is not implemented in Foundation on Linux, so rename(2) does the swap.
                let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(Self.fileName).\(UUID().uuidString).tmp")
                guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
                guard rename(temporary.path, file.path) == 0 else {
                    try? FileManager.default.removeItem(at: temporary)
                    return false
                }
                #endif
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                return true
            } catch {
                return false
            }
        }
    }
}
