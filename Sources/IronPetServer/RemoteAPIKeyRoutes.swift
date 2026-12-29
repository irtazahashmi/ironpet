import Foundation
import IronPetCore

extension RemoteServer {
    /// The saved API keys (Settings, API keys) for the desktop app. A value goes in and never comes out: no answer holds a key's value or any
    /// form of it. Only the desktop app with Full control may ask, and only a server that has a secret store answers.
    func addAPIKeyRoutes(to router: Router) {
        router.get("/v1/api-keys") { [self] _, context in
            await self.apiKeysCall(context) { keys in Self.apiKeysBody(keys) }
        }
        router.post("/v1/api-keys") { [self] request, context in
            let body = (try? await Self.object(request, context)) ?? [:]
            return await self.apiKeysCall(context) { keys in
                let title = try Self.keyText(body, "title", limit: Self.apiKeyTitleLimit)
                let value = try Self.keyText(body, "value", limit: Self.apiKeyValueLimit)
                let use = try Self.keyUse(body["use"])
                try Self.keyChange { try keys.add(title: title, value: value, use: use) }
                return Self.apiKeysBody(keys)
            }
        }
        // Registered before `:id/value`, so a use named `value` reaches the selection.
        router.put("/v1/api-keys/selected/:use") { [self] request, context in
            let name = Self.parameter(context, "use")
            let body = (try? await Self.object(request, context)) ?? [:]
            return await self.apiKeysCall(context) { keys in
                guard let use = APIKeyUse(rawValue: name) else { throw RemoteFailure.invalid("unknown feature") }
                guard body.keys.contains("id") else { throw RemoteFailure.invalid("id must be a key id or null") }
                if body["id"] is NSNull {
                    keys.select(use, nil)
                } else if let id = body["id"] as? String, id.count <= Self.apiKeyTitleLimit {
                    guard keys.choices(for: use).contains(where: { $0.id == id }) else { throw RemoteFailure.invalid("that key cannot be used for this feature") }
                    keys.select(use, id)
                } else {
                    throw RemoteFailure.invalid("id must be a key id or null")
                }
                return Self.apiKeysBody(keys)
            }
        }
        router.patch("/v1/api-keys/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = (try? await Self.object(request, context)) ?? [:]
            return await self.apiKeysCall(context) { keys in
                let title = try Self.keyText(body, "title", limit: Self.apiKeyTitleLimit)
                try Self.keyChange { try keys.rename(id, to: title) }
                return Self.apiKeysBody(keys)
            }
        }
        router.put("/v1/api-keys/:id/value") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = (try? await Self.object(request, context)) ?? [:]
            return await self.apiKeysCall(context) { keys in
                let value = try Self.keyText(body, "value", limit: Self.apiKeyValueLimit)
                try Self.keyChange { try keys.replace(id, value: value) }
                return Self.apiKeysBody(keys)
            }
        }
        router.delete("/v1/api-keys/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.apiKeysCall(context) { keys in
                guard keys.title(of: id) != nil else { throw Self.unknownKey() }
                let affected = keys.remove(id)
                // A store that cannot delete the value keeps the key in the list, so nothing is orphaned. Say so.
                guard keys.title(of: id) == nil else {
                    throw RemoteFailure(status: 500, code: APIError.Code.failed.rawValue, message: "the server's secret store refused to delete the key, so it stays in the list")
                }
                var body = Self.apiKeysBody(keys)
                body["affected"] = affected.map(\.featureName)
                return body
            }
        }
    }

    private nonisolated static var apiKeyTitleLimit: Int { 100 }
    private nonisolated static var apiKeyValueLimit: Int { 4096 }

    /// The desktop gate of every route above. `host.desktop` is the rule of the desktop-only routes: another device gets `desktop_only`.
    private func apiKeysCall(_ context: RemoteContext, _ body: @MainActor (APIKeys) throws -> [String: Any]) async -> Response {
        await desktopHost(context) { host in
            guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
            guard self.secrets != nil else {
                throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "this host has no secret store")
            }
            return try body(host.api.apiKeys)
        }
    }

    /// Text of at most `limit` characters under `name`. The message never holds what the client sent.
    private nonisolated static func keyText(_ body: [String: Any], _ name: String, limit: Int) throws -> String {
        guard let text = body[name] as? String, text.count <= limit else { throw RemoteFailure.invalid("\(name) must be text of up to \(limit) characters") }
        return text
    }

    private nonisolated static func keyUse(_ raw: Any?) throws -> APIKeyUse? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let name = raw as? String, let use = APIKeyUse(rawValue: name) else { throw RemoteFailure.invalid("unknown feature") }
        return use
    }

    private nonisolated static func unknownKey() -> RemoteFailure {
        RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: APIKeyError.unknownKey.errorDescription ?? "unknown key")
    }

    /// Runs a change and turns an `APIKeyError` into the answer: a bad title or value is the client's, an unknown key is a 404, a refusing
    /// store is a 500. No message holds a value.
    private nonisolated static func keyChange(_ change: () throws -> Void) throws {
        do { try change() } catch let error as APIKeyError {
            switch error {
            case .unknownKey: throw unknownKey()
            case .storeRefused:
                throw RemoteFailure(status: 500, code: APIError.Code.failed.rawValue, message: "the server's secret store refused the key, so nothing was saved")
            case .emptyTitle, .emptyValue, .duplicateTitle: throw RemoteFailure.invalid(error.errorDescription ?? "invalid key")
            }
        }
    }

    /// The list: each key with the features that use it, and each feature with its choice and the keys it may pick.
    @MainActor static func apiKeysBody(_ keys: APIKeys) -> [String: Any] {
        let rows: [[String: Any]] = keys.keys.map { entry in
            ["id": entry.id, "title": entry.title, "used_by": keys.uses(of: entry.id).map { ["use": $0.rawValue, "name": $0.featureName] }]
        }
        let features: [[String: Any]] = APIKeyUse.allCases.map { use in
            let selected: Any = keys.selectedID(for: use).map { $0 as Any } ?? NSNull()
            return ["use": use.rawValue, "name": use.featureName, "selected": selected, "choices": keys.choices(for: use).map(\.id)]
        }
        return ["keys": rows, "features": features]
    }
}
