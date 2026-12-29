import Foundation
import IronPetKit

/// The browser sign-ins the host is finishing for the desktop app. A sign-in outlives the request that started it: the host waits for the
/// browser to come back to its loopback listener, and the desktop app asks `GET /v1/connections/sign-ins/:id` until it is done.
@MainActor
package final class RemoteSignIns {
    package enum State: String, Sendable { case waiting, done, failed }

    private struct Entry {
        var key: String
        var state: State = .waiting
        var error: String?
        var connectionID: String?
        var listener: (any ComposioRedirectListener)?
    }

    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var tasks: [String: Task<Void, Never>] = [:]

    package init() {}

    /// Starts a sign-in under `key`, which replaces a waiting sign-in with the same key. Answers the id and the page to open in the browser.
    /// `work` receives the browser and answers the id of the connection it saved. Throws when the sign-in ended before it had a page.
    package func start(key: String, listener: any ComposioRedirectListener,
                       work: @escaping @MainActor (ConnectionsAPI.Browser) async throws -> String) async throws -> (id: String, url: URL) {
        if let old = order.first(where: { entries[$0]?.key == key && entries[$0]?.state == .waiting }) { _ = cancel(old) }
        let id = UUID().uuidString
        entries[id] = Entry(key: key, listener: listener)
        order.append(id)
        while order.count > 20 { let dropped = order.removeFirst(); _ = cancel(dropped); entries[dropped] = nil; tasks[dropped] = nil }
        let (links, link) = AsyncStream<URL?>.makeStream()
        let browser = ConnectionsAPI.Browser(redirect: { try await listener.start() }, authorize: { url in
            link.yield(url)
            return try await listener.result()
        })
        tasks[id] = Task { @MainActor [weak self] in
            var failure: String?
            var connection: String?
            do { connection = try await work(browser) } catch { failure = error.localizedDescription }
            link.yield(nil)
            link.finish()
            guard let self, self.entries[id]?.state == .waiting else { return }
            self.entries[id]?.state = failure == nil ? .done : .failed
            self.entries[id]?.error = failure
            self.entries[id]?.connectionID = connection
            self.entries[id]?.listener = nil
            self.tasks[id] = nil
        }
        for await url in links {
            guard let url else { break }
            return (id, url)
        }
        let message = entries[id]?.error ?? "The sign-in could not start."
        entries[id] = nil
        order.removeAll { $0 == id }
        throw RemoteFailure(status: 502, code: "connection", message: message)
    }

    package func status(_ id: String) -> [String: Any]? {
        guard let entry = entries[id] else { return nil }
        return ["state": entry.state.rawValue, "error": entry.error ?? NSNull(), "connection_id": entry.connectionID ?? NSNull()]
    }

    /// Stops a waiting sign-in. A finished one keeps its answer.
    package func cancel(_ id: String) -> [String: Any]? {
        guard var entry = entries[id] else { return nil }
        if entry.state == .waiting {
            entry.state = .failed
            entry.error = "cancelled"
            entry.listener?.cancel()
            entry.listener = nil
            entries[id] = entry
            tasks[id]?.cancel()
            tasks[id] = nil
        }
        return status(id)
    }
}

/// The apps connected straight to an MCP server and the user's custom servers, for the Windows and Linux desktop app. Every route here,
/// reads too, is for the desktop app on this machine. A secret goes to the host's secret store and is never answered or logged: the
/// answers say only `has_secret`, and an edit that leaves a secret field blank keeps the stored value. Nothing here calls Composio.
@MainActor
package struct RemoteConnections {
    package init(connections: ConnectionsAPI?, desktop: Bool, sameMachine: Bool, signIns: RemoteSignIns, redirect: (@Sendable () -> any ComposioRedirectListener)? = nil,
                 redirects: RemoteRedirects, device: String, catalog: ComposioCatalog = .shared) {
        self.connections = connections
        self.desktop = desktop
        self.sameMachine = sameMachine
        self.signIns = signIns
        self.redirects = redirects
        self.device = device
        self.redirect = redirect
        self.catalog = catalog
    }

    private let connections: ConnectionsAPI?
    private let desktop: Bool
    /// `RemoteDesktopHost.isSameMachineDesktop(_:local:)`. A custom server that runs a command starts a program on this computer, so it
    /// stays here. A browser sign-in from another computer is relayed (`RemoteRedirects`).
    private let sameMachine: Bool
    private let signIns: RemoteSignIns
    private let redirects: RemoteRedirects
    private let device: String
    private let redirect: (@Sendable () -> any ComposioRedirectListener)?
    private let catalog: ComposioCatalog

    private func api() throws -> ConnectionsAPI {
        guard desktop else { throw RemoteDesktopHost.desktopOnly() }
        guard let connections else { throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "this host keeps no connections") }
        return connections
    }

    /// The listener of one browser sign-in. The desktop app on this computer gets the host's own. One on another computer sends `redirect`
    /// and gets a relay, whose id the answer carries as `redirect_id`. Without a `redirect` it gets `server_computer_only`.
    private func listener(_ body: [String: Any]) throws -> (listener: any ComposioRedirectListener, relay: String?) {
        if sameMachine {
            guard let redirect else { throw RemoteDesktopHost.unavailable("Signing in with the browser") }
            return (redirect(), nil)
        }
        guard let address = try RemoteRedirects.redirect(in: body) else {
            throw RemoteDesktopHost.serverComputerOnly(reason: "the browser sign-in returns to this computer's loopback address, which a browser on another computer cannot reach. Update the desktop app to sign in from another computer.")
        }
        let relayed = redirects.relay(device: device, redirect: address)
        return (relayed.listener, relayed.id)
    }

    private static func fail(_ error: Error) -> RemoteFailure {
        if let failure = error as? RemoteFailure { return failure }
        return RemoteFailure(status: 502, code: "connection", message: error.localizedDescription)
    }

    private static func slug(_ text: String) throws -> String {
        let slug = text.lowercased()
        guard (1...64).contains(slug.count), slug.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            throw RemoteFailure.invalid("an app is named by its slug, such as notion")
        }
        return slug
    }

    /// A shell-style variable name, so a key cannot carry `=` or reach the loader through an odd spelling.
    private static func isEnvironmentName(_ name: String) -> Bool {
        guard (1...200).contains(name.count), let first = name.unicodeScalars.first, first.isASCII, first == "_" || CharacterSet.letters.contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && ($0 == "_" || CharacterSet.alphanumerics.contains($0)) }
    }

    private static func notFound(_ what: String) -> RemoteFailure {
        RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: what)
    }

    // MARK: Answers

    private func object(_ connection: Connection, _ api: ConnectionsAPI) -> [String: Any] {
        var hasSecret = connection.route == .direct
        if connection.route == .custom, let draft = api.editableDraft(connection.id) {
            hasSecret = !(draft.token ?? "").isEmpty || !(draft.headerValue ?? "").isEmpty || draft.environment.values.contains { !$0.isEmpty }
                || connection.auth == .oauth
        }
        return [
            "id": connection.id, "app": connection.app ?? NSNull(), "name": connection.name, "route": connection.route.rawValue,
            "url": connection.url?.absoluteString ?? NSNull(), "command": connection.command ?? NSNull(), "arguments": connection.arguments,
            "environment_names": connection.environmentNames, "auth": connection.auth.rawValue, "header_name": connection.headerName ?? NSNull(),
            "enabled": connection.enabled, "has_secret": hasSecret,
        ]
    }

    private func list(_ api: ConnectionsAPI) -> [[String: Any]] {
        api.connections.filter { $0.route == .direct || $0.route == .custom }.map { object($0, api) }
    }

    // MARK: Routes

    /// `GET /v1/connections`. `check` also tries every turned-on custom server and lists why one cannot be reached.
    package func status(check: Bool) async throws -> [String: Any] {
        let api = try api()
        let problems = check ? await api.problems() : [:]
        return ["connections": list(api), "problems": problems]
    }

    /// `POST /v1/connections/apps/:slug/connect`.
    package func connect(_ slug: String, _ body: [String: Any] = [:]) async throws -> [String: Any] {
        let api = try api()
        let slug = try Self.slug(slug)
        guard let entry = catalog.entry(slug), entry.route == .direct, entry.url != nil else {
            throw RemoteFailure.invalid("\(catalog.name(of: slug)) has no direct connection")
        }
        if api.directConnection(for: slug) != nil { return ["connected": true] }
        let (listener, relay) = try listener(body)
        let started = try await signIns.start(key: "app:\(entry.slug)", listener: listener) { browser in
            try await api.connectDirect(app: entry.slug, browser: browser).id
        }
        return answer(started, relay)
    }

    private func answer(_ started: (id: String, url: URL), _ relay: String?) -> [String: Any] {
        var answer: [String: Any] = ["sign_in": started.id, "url": started.url.absoluteString]
        if let relay { answer["redirect_id"] = relay }
        return answer
    }

    /// `GET /v1/connections/sign-ins/:id`.
    package func signIn(_ id: String) throws -> [String: Any] {
        _ = try api()
        guard let status = signIns.status(id) else { throw Self.notFound("no sign-in \"\(id)\"") }
        return status
    }

    /// `DELETE /v1/connections/sign-ins/:id`.
    package func cancelSignIn(_ id: String) throws -> [String: Any] {
        _ = try api()
        guard let status = signIns.cancel(id) else { throw Self.notFound("no sign-in \"\(id)\"") }
        return status
    }

    /// `DELETE /v1/connections/:id`.
    package func remove(_ id: String) async throws -> [String: Any] {
        let api = try api()
        guard let connection = api.connection(id), connection.route != .composio else { throw Self.notFound("no connection \"\(id)\"") }
        await api.remove(id)
        return ["connections": list(api)]
    }

    /// `PATCH /v1/connections/:id` with `{enabled}`.
    package func setEnabled(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        let api = try api()
        guard let connection = api.connection(id), connection.route != .composio else { throw Self.notFound("no connection \"\(id)\"") }
        guard let enabled = (body["enabled"] as? NSNumber), enabled.isJSONBoolean else { throw RemoteFailure.invalid("enabled must be true or false") }
        api.setEnabled(id, enabled.boolValue)
        return ["connections": list(api)]
    }

    // MARK: Custom servers

    private static func text(_ body: [String: Any], _ key: String, limit: Int = 4096) throws -> String? {
        guard let value = body[key], !(value is NSNull) else { return nil }
        guard let text = value as? String, text.count <= limit else { throw RemoteFailure.invalid("\(key) must be text of up to \(limit) characters") }
        return text
    }

    /// The form the desktop app sent. A blank secret takes the stored one when `existing` names a custom connection.
    private func draft(_ body: [String: Any], existing: String?, _ api: ConnectionsAPI) throws -> ConnectionsAPI.Draft {
        let name = try Self.text(body, "name", limit: 200) ?? ""
        let command = try Self.text(body, "command")
        let rawURL = try Self.text(body, "url")
        var arguments: [String] = []
        if let raw = body["arguments"], !(raw is NSNull) {
            guard let list = raw as? [String], list.count <= 64, list.allSatisfy({ $0.count <= 4096 }) else { throw RemoteFailure.invalid("arguments must be a list of text") }
            arguments = list
        }
        var environment: [String: String] = [:]
        if let raw = body["environment"], !(raw is NSNull) {
            guard let map = raw as? [String: String], map.count <= 64, map.allSatisfy({ Self.isEnvironmentName($0.key) && $0.value.count <= 4096 }) else {
                throw RemoteFailure.invalid("environment must map names such as API_KEY to text")
            }
            environment = map
        }
        guard let auth = Connection.Auth(rawValue: try Self.text(body, "auth", limit: 20) ?? "none") else {
            throw RemoteFailure.invalid("auth must be oauth, token, header or none")
        }
        var token = try Self.text(body, "token")
        var headerValue = try Self.text(body, "header_value")
        let isCommand = !(command ?? "").isEmpty || (command != nil && rawURL == nil)
        if isCommand, !sameMachine {
            throw RemoteDesktopHost.serverComputerOnly(reason: "a custom server that runs a command starts a program on this computer. Full control does not include running commands.")
        }
        if let existing {
            guard let stored = api.editableDraft(existing) else { throw Self.notFound("no custom server \"\(existing)\"") }
            // A stored secret goes only to the address and sign-in it was saved for, so a changed URL cannot send it elsewhere.
            let sameTarget = !isCommand && stored.url == rawURL.flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } && stored.auth == auth
            let sameCommand = isCommand && stored.command == command
            if (token ?? "").isEmpty, auth == .token, sameTarget { token = stored.token }
            if (headerValue ?? "").isEmpty, auth == .header, sameTarget { headerValue = stored.headerValue }
            if sameCommand { for (key, value) in environment where value.isEmpty { environment[key] = stored.environment[key] ?? "" } }
        }
        let draft = ConnectionsAPI.Draft(name: name, url: isCommand ? nil : rawURL.flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) },
                                         command: isCommand ? command : nil, arguments: arguments, auth: isCommand ? .none : auth,
                                         token: auth == .token ? token : nil, headerName: auth == .header ? try Self.text(body, "header_name", limit: 200) : nil,
                                         headerValue: auth == .header ? headerValue : nil, environment: environment)
        do { try ConnectionsAPI.validate(draft) } catch { throw RemoteFailure.invalid(error.localizedDescription) }
        return draft
    }

    private static func existingID(_ body: [String: Any]) throws -> String? { try text(body, "id", limit: 100) }

    /// `POST /v1/connections/custom/test`.
    package func test(_ body: [String: Any]) async throws -> [String: Any] {
        let api = try api()
        var existing = try Self.existingID(body)
        if let id = existing, api.connection(id)?.route != .custom { existing = nil }
        let draft = try draft(body, existing: existing, api)
        let confirmed = (body["confirmed"] as? NSNumber)?.isJSONBoolean == true && (body["confirmed"] as? NSNumber)?.boolValue == true
        if draft.command != nil, !confirmed { throw RemoteFailure.invalid("confirm the command before it runs, with confirmed: true") }
        do {
            let tools = try await api.test(draft, confirmed: confirmed)
            return ["tools": tools.map { ["name": $0.name, "description": $0.description ?? NSNull()] as [String: Any] }]
        } catch { throw Self.fail(error) }
    }

    /// `POST /v1/connections/custom`.
    package func add(_ body: [String: Any]) async throws -> [String: Any] {
        let api = try api()
        let draft = try draft(body, existing: nil, api)
        if draft.command == nil, draft.auth == .oauth {
            let (listener, relay) = try listener(body)
            let started = try await signIns.start(key: "custom:\(UUID().uuidString)", listener: listener) { browser in
                try await api.addCustom(draft, browser: browser).id
            }
            return answer(started, relay)
        }
        do { return ["connection": object(try await api.addCustom(draft), api)] } catch { throw Self.fail(error) }
    }

    /// `PUT /v1/connections/custom/:id`.
    package func update(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        let api = try api()
        guard let connection = api.connection(id), connection.route != .composio else { throw Self.notFound("no connection \"\(id)\"") }
        guard connection.route == .custom else { throw RemoteFailure.invalid("only a custom server can be edited") }
        let draft = try draft(body, existing: id, api)
        do { try api.update(id, with: draft) } catch { throw Self.fail(error) }
        guard let saved = api.connection(id) else { throw Self.notFound("no connection \"\(id)\"") }
        return ["connection": object(saved, api)]
    }
}
