import Foundation

/// The calls only the ironpet Mac app on the server's own computer may make. Any other caller gets `403 desktop_only` (or, for the
/// settings, the phone's short answer).
extension IronPetClient {
    /// The whole settings, as `config.json` encodes them.
    public func fullSettings() async throws -> Data { try await perform(request("GET", APIPath.settings)) }

    /// A JSON merge patch over the whole settings. A bad value is a `400` with the validator's message and changes nothing. The answer
    /// is the whole settings after the change.
    public func patchFullSettings(_ patch: [String: Any]) async throws -> Data {
        try await perform(request("PATCH", APIPath.settings, body: try JSONSerialization.data(withJSONObject: patch)))
    }

    public func apiKeys() async throws -> APIKeyListResponse { try await get(APIKeyListResponse.self, APIPath.apiKeys) }

    /// Saves a key and, with `use`, selects it for that feature. The value goes to the server and never comes back.
    @discardableResult
    public func addAPIKey(title: String, value: String, use: String? = nil) async throws -> RemoteAPIKeyAdded {
        var json: [String: Any] = ["title": title, "value": value]
        if let use { json["use"] = use }
        return try await post(RemoteAPIKeyAdded.self, APIPath.apiKeys, json: json)
    }

    public func replaceAPIKey(id: String, value: String) async throws {
        _ = try await perform(request("PUT", APIPath.apiKey(id), body: try JSONSerialization.data(withJSONObject: ["value": value])))
    }

    public func renameAPIKey(id: String, title: String) async throws {
        _ = try await perform(request("PUT", APIPath.apiKey(id), body: try JSONSerialization.data(withJSONObject: ["title": title])))
    }

    @discardableResult
    public func deleteAPIKey(id: String) async throws -> RemoteAPIKeyRemoved {
        try decode(RemoteAPIKeyRemoved.self, from: try await perform(request("DELETE", APIPath.apiKey(id))))
    }

    /// Selects the key `id` for the feature `use`, or none with nil.
    public func selectAPIKey(use: String, id: String?) async throws {
        let json: [String: Any] = ["use": use, "id": id ?? NSNull()]
        _ = try await perform(request("PUT", APIPath.apiKeySelection, body: try JSONSerialization.data(withJSONObject: json)))
    }

    /// The folder permissions of the server process (Full Disk Access, Desktop, Documents, Downloads), read without a prompt.
    public func serverPermissions() async throws -> [RemoteServerPermission] {
        try await get(ServerPermissionListResponse.self, APIPath.settingsPermissions).permissions
    }

    @discardableResult
    public func approveAutomation(id: String) async throws -> RemoteAutomation { try await post(RemoteAutomation.self, APIPath.approveAutomation(id)) }

    @discardableResult
    public func rejectAutomation(id: String) async throws -> RemoteAutomation { try await post(RemoteAutomation.self, APIPath.rejectAutomation(id)) }
}
