import Foundation
import IronPetKit

/// A folder permission of the server process. The server is its own program on a Mac, so macOS keeps these apart from the Mac app's.
package enum ServerPermission: String, CaseIterable, Sendable {
    case fullDiskAccess = "full_disk_access"
    case desktop, documents, downloads

    package var title: String {
        switch self {
        case .fullDiskAccess: return "Full Disk Access"
        case .desktop: return "Desktop folder"
        case .documents: return "Documents folder"
        case .downloads: return "Downloads folder"
        }
    }

    package var purpose: String {
        switch self {
        case .fullDiskAccess: return "Lets agents and automations that run on the server read any folder without asking again."
        case .desktop: return "Lets agents and automations that run on the server read files in Desktop."
        case .documents: return "Lets agents and automations that run on the server read files in Documents."
        case .downloads: return "Lets agents and automations that run on the server read files in Downloads."
        }
    }
}

package enum ServerPermissionState: String, Sendable {
    case granted
    case denied
    /// macOS has not asked yet, so a first use shows its prompt.
    case notAsked = "not_asked"
    /// This server cannot tell.
    case unknown
}

/// Reads the state of the server's own folder permissions. An implementation must not cause a prompt: it reads the state and never
/// touches a protected folder to find out.
package protocol ServerPermissionProbe: Sendable {
    func state(of permission: ServerPermission) -> ServerPermissionState
}

/// A probe for a host that cannot tell. Every permission is `unknown`.
package struct UnsupportedServerPermissionProbe: ServerPermissionProbe {
    package init() {}
    package func state(of permission: ServerPermission) -> ServerPermissionState { .unknown }
}

/// What only the ironpet Mac app on the server's own computer may do (`RemoteDesktopHost.isSameMachineMacApp`): the whole settings,
/// the saved API keys and the server's folder permissions. A value of a key never leaves `APIKeys` and is in no answer, error or event.
@MainActor
package struct RemoteMacApp {
    package init(api: IronPetAPI, allowed: Bool) {
        self.api = api
        self.allowed = allowed
    }

    package let api: IronPetAPI
    /// `RemoteDesktopHost.isSameMachineMacApp` for the calling device and connection, read from the stored device on every request.
    package let allowed: Bool

    package static func macAppOnly() -> RemoteFailure {
        RemoteFailure(status: 403, code: "desktop_only", message: "Only the ironpet Mac app on the computer that runs ironpet can do this.")
    }

    package func require() throws {
        guard allowed else { throw Self.macAppOnly() }
    }

    // MARK: Settings

    /// The whole `Config`, as `config.json` encodes it. It holds the ids and titles of API keys, never a value.
    package func settings() -> [String: Any] { SettingsCatalog.encodeObject(api.settings.config) }

    /// A JSON merge patch over the whole settings. Every leaf goes through `SettingsAPI.set`, so a value the Settings pages would refuse is
    /// a 400 with the validator's message, and a patch with one bad value changes nothing.
    package func patchSettings(_ patch: [String: Any]) throws -> [String: Any] {
        guard !patch.isEmpty else { throw RemoteFailure.invalid("the patch is empty") }
        let leaves = SettingsCatalog.flatten(api.settings.config)
        var changes: [(key: String, value: Any)] = []
        func walk(_ object: [String: Any], prefix: String) {
            for (key, value) in object.sorted(by: { $0.key < $1.key }) {
                let path = prefix + key
                if leaves[path] == nil, let nested = value as? [String: Any], !nested.isEmpty {
                    walk(nested, prefix: path + ".")
                } else {
                    changes.append((path, value))
                }
            }
        }
        walk(patch, prefix: "")
        let before = api.settings.config
        try api.settings.set(changes)
        // Turning auto-approve on approves what already waits, as the Mac's switch does.
        if !before.automations.autoApprove, api.settings.config.automations.autoApprove { api.automations.reviewApprovals() }
        // The Telegram switch starts or stops the polling, as the Mac's does.
        if before.telegram.enabled != api.settings.config.telegram.enabled { api.telegram?.setEnabled(api.settings.config.telegram.enabled) }
        return settings()
    }

    // MARK: API keys

    private static func feature(_ use: APIKeyUse) -> RemoteAPIKeyFeature { RemoteAPIKeyFeature(id: use.rawValue, name: use.featureName) }

    package func apiKeys() -> APIKeyListResponse {
        let keys = api.apiKeys
        return APIKeyListResponse(
            keys: keys.keys.map { RemoteAPIKey(id: $0.id, title: $0.title, uses: keys.uses(of: $0.id).map(Self.feature)) },
            features: APIKeyUse.allCases.map { use in
                RemoteAPIKeySlot(id: use.rawValue, name: use.featureName, selected: keys.selectedID(for: use), choices: keys.choices(for: use).map(\.id))
            })
    }

    private static func failure(_ error: APIKeyError) -> RemoteFailure {
        switch error {
        case .unknownKey: return RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: error.localizedDescription)
        case .storeRefused: return RemoteFailure(status: 500, code: APIError.Code.failed.rawValue, message: error.localizedDescription)
        default: return RemoteFailure.invalid(error.localizedDescription)
        }
    }

    private static func use(_ raw: Any?) throws -> APIKeyUse {
        guard let raw = raw as? String, let use = APIKeyUse(rawValue: raw) else {
            throw RemoteFailure.invalid("use must be one of \(APIKeyUse.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return use
    }

    /// `{title, value, use?}`. With `use` the new key is selected for that feature. A new key has no other user, so every feature may take it.
    package func addKey(_ body: [String: Any]) throws -> RemoteAPIKeyAdded {
        guard let title = body["title"] as? String, let value = body["value"] as? String else { throw RemoteFailure.invalid("title and value are required") }
        let use = try body["use"].flatMap { $0 is NSNull ? nil : try Self.use($0) }
        do {
            let entry = try api.apiKeys.add(title: title, value: value, use: use)
            return RemoteAPIKeyAdded(id: entry.id, title: entry.title)
        } catch let error as APIKeyError {
            throw Self.failure(error)
        }
    }

    /// `{value?, title?}`: a new value for the key, a new title, or both. At least one is required.
    package func updateKey(_ id: String, _ body: [String: Any]) throws -> RemoteAPIKeyAdded {
        let value = body["value"] as? String, title = body["title"] as? String
        guard value != nil || title != nil else { throw RemoteFailure.invalid("value or title is required") }
        guard api.apiKeys.title(of: id) != nil else { throw Self.failure(.unknownKey) }
        do {
            if let title { try api.apiKeys.rename(id, to: title) }
            if let value { try api.apiKeys.replace(id, value: value) }
        } catch let error as APIKeyError {
            throw Self.failure(error)
        }
        return RemoteAPIKeyAdded(id: id, title: api.apiKeys.title(of: id) ?? "")
    }

    package func removeKey(_ id: String) throws -> RemoteAPIKeyRemoved {
        guard api.apiKeys.title(of: id) != nil else { throw Self.failure(.unknownKey) }
        let affected = api.apiKeys.remove(id)
        // A store that refused the delete keeps the key in the list, so the answer says so instead of claiming it is gone.
        guard api.apiKeys.title(of: id) == nil else { throw Self.failure(.storeRefused) }
        return RemoteAPIKeyRemoved(removed: id, affected: affected.map(Self.feature))
    }

    /// `{use, id}`: `id` null clears the selection. The key must be one `APIKeys.choices` lists for that feature.
    package func select(_ body: [String: Any]) throws -> RemoteAPIKeySlot {
        let use = try Self.use(body["use"])
        let id: String?
        switch body["id"] {
        case nil, is NSNull: id = nil
        case let text as String: id = text
        default: throw RemoteFailure.invalid("id must be a key id or null")
        }
        if let id {
            guard api.apiKeys.title(of: id) != nil else { throw Self.failure(.unknownKey) }
            guard api.apiKeys.choices(for: use).contains(where: { $0.id == id }) else {
                throw RemoteFailure.invalid("\(use.featureName) cannot use that key.")
            }
        }
        api.apiKeys.select(use, id)
        return RemoteAPIKeySlot(id: use.rawValue, name: use.featureName, selected: api.apiKeys.selectedID(for: use),
                                choices: api.apiKeys.choices(for: use).map(\.id))
    }

    // MARK: Permissions

    /// The server process's folder permissions. The probe reads them without a prompt.
    package static func permissions(probe: any ServerPermissionProbe) -> ServerPermissionListResponse {
        ServerPermissionListResponse(permissions: ServerPermission.allCases.map { permission in
            RemoteServerPermission(id: permission.rawValue, name: permission.title, state: probe.state(of: permission).rawValue, detail: permission.purpose)
        })
    }
}
