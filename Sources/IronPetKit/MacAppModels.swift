import Foundation

/// What only the ironpet Mac app on the server's own computer may ask: the saved API keys without their values, and the server's folder
/// permissions. Every other caller gets `403 desktop_only`.

/// A feature that uses a key, as `GET /v1/api-keys` names it.
public struct RemoteAPIKeyFeature: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

/// One saved key: its id and title, and the features that use it. The value never appears.
public struct RemoteAPIKey: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var uses: [RemoteAPIKeyFeature]
    public init(id: String, title: String, uses: [RemoteAPIKeyFeature]) { self.id = id; self.title = title; self.uses = uses }
}

/// What one feature has selected and which keys it may pick. `selected` is a key id.
public struct RemoteAPIKeySlot: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var selected: String?
    public var choices: [String]
    public init(id: String, name: String, selected: String?, choices: [String]) {
        self.id = id; self.name = name; self.selected = selected; self.choices = choices
    }
}

/// `GET /v1/api-keys`.
public struct APIKeyListResponse: Codable, Equatable, Sendable {
    public var keys: [RemoteAPIKey]
    public var features: [RemoteAPIKeySlot]
    public init(keys: [RemoteAPIKey], features: [RemoteAPIKeySlot]) { self.keys = keys; self.features = features }
}

/// The answer of `POST /v1/api-keys`.
public struct RemoteAPIKeyAdded: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}

/// The answer of `DELETE /v1/api-keys/:id`: the features that have no key selected now.
public struct RemoteAPIKeyRemoved: Codable, Equatable, Sendable {
    public var removed: String
    public var affected: [RemoteAPIKeyFeature]
    public init(removed: String, affected: [RemoteAPIKeyFeature]) { self.removed = removed; self.affected = affected }
}

/// One folder permission of the server process. `state` is `granted`, `denied`, `not_asked` or `unknown`.
public struct RemoteServerPermission: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var state: String
    public var detail: String
    public init(id: String, name: String, state: String, detail: String) { self.id = id; self.name = name; self.state = state; self.detail = detail }
}

/// `GET /v1/settings/permissions`.
public struct ServerPermissionListResponse: Codable, Equatable, Sendable {
    public var permissions: [RemoteServerPermission]
    public init(permissions: [RemoteServerPermission]) { self.permissions = permissions }
}
