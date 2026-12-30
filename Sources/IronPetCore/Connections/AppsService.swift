import Foundation
import IronPetKit

/// What the three app tools do. It reads the connections and the Composio sign-in on every call, so a server added, removed or turned
/// off in the middle of a session shows at once. It keeps only when each connection's tools were last fetched, the paging cursors and a short cache of Composio schemas.
@MainActor
package final class AppsService {
    package static let sizeLimit = 16_000
    package static let cursorLifetime: TimeInterval = 600
    package static let refreshAfter: TimeInterval = 600
    package static let defaultLimit = 8
    package static let maximumLimit = 25
    package static let composioKey = "composio"

    private let connections: ConnectionsAPI
    private let composio: ComposioAPI?
    private let catalog: ComposioCatalog
    private let approver: AppsApprover
    private let now: () -> Date
    private let calendarHint: Bool
    private var fetched: [String: Date] = [:]
    private var cursors: [String: (text: [Character], offset: Int, created: Date)] = [:]
    private var composioSchemas: [String: (schema: [String: Any]?, fetched: Date)] = [:]

    package init(connections: ConnectionsAPI, composio: ComposioAPI? = nil, catalog: ComposioCatalog = .shared, approver: AppsApprover,
                 now: @escaping () -> Date = Date.init, calendarHint: Bool = false) {
        self.calendarHint = calendarHint
        self.connections = connections
        self.composio = composio
        self.catalog = catalog
        self.approver = approver
        self.now = now
    }

    // MARK: Listing

    /// The three tool definitions for `tools/list`.
    package func definitions() -> [[String: Any]] { AppsMCP.definitions(connected: connectedAppNames()) }

    /// The names of the connected apps: direct and custom connections that are on, and the apps Composio holds, while it is signed in.
    package func connectedAppNames() -> [String] {
        var names = activeConnections().map(\.name)
        for slug in composioConnectedSlugs() {
            let name = catalog.name(of: slug)
            if !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { names.append(name) }
        }
        return names
    }

    private func activeConnections() -> [Connection] { connections.connections.filter { $0.enabled && $0.route != .composio } }

    private func composioConnectedSlugs() -> [String] {
        guard let composio, composio.isSignedIn else { return [] }
        var slugs = composio.apps.filter(\.connected).map(\.slug)
        for slug in composio.known.slugs where !slugs.contains(slug) { slugs.append(slug) }
        return slugs
    }

    /// The key in a tool name for each active connection: the app slug of a direct app, the slug of a custom server's name made unique.
    private func keys() -> [(key: String, connection: Connection)] {
        var taken: Set<String> = [Self.composioKey]
        var result: [(String, Connection)] = []
        for connection in activeConnections() where connection.route == .direct {
            let key = connection.app ?? Self.slug(connection.name)
            taken.insert(key)
            result.append((key, connection))
        }
        for connection in activeConnections() where connection.route == .custom {
            let base = Self.slug(connection.name)
            var key = base, number = 2
            while taken.contains(key) { key = "\(base)-\(number)"; number += 1 }
            taken.insert(key)
            result.append((key, connection))
        }
        return result
    }

    package static func slug(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        let words = folded.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
        let slug = words.joined(separator: "-")
        return slug.isEmpty ? "app" : slug
    }

    // MARK: Calls

    /// Runs one of the three tools. `caller` and `agent` come from the request's headers.
    package func call(_ name: String, _ arguments: [String: Any], caller: String?, agent: String?) async -> (text: String, isError: Bool) {
        switch name {
        case AppsMCP.searchName: return await search(arguments)
        case AppsMCP.describeName: return await describe(arguments)
        default: return await run(arguments, caller: caller, agent: agent)
        }
    }

    // MARK: apps_search

    private struct Fetch { var key: String; var connection: Connection; var tools: [MCPTool]; var failure: String? }

    /// The tools of every active connection. A server that cannot be reached is named in `unreachable`, and the others still answer.
    private func fetchAll() async -> [Fetch] {
        let pairs = keys()
        let stale = Set(pairs.filter { fetched[$0.connection.id].map { now().timeIntervalSince($0) > Self.refreshAfter } ?? false }.map(\.connection.id))
        let connections = connections
        var results: [String: Fetch] = [:]
        await withTaskGroup(of: Fetch.self) { group in
            for (key, connection) in pairs {
                let refresh = stale.contains(connection.id)
                group.addTask { @MainActor in
                    do {
                        let tools = try await connections.tools(of: connection.id, refresh: refresh, confirmed: true)
                        return Fetch(key: key, connection: connection, tools: tools, failure: nil)
                    } catch {
                        return Fetch(key: key, connection: connection, tools: [], failure: error.localizedDescription)
                    }
                }
            }
            for await fetch in group { results[fetch.connection.id] = fetch }
        }
        for fetch in results.values where fetch.failure == nil {
            if stale.contains(fetch.connection.id) || fetched[fetch.connection.id] == nil { fetched[fetch.connection.id] = now() }
        }
        return pairs.compactMap { results[$0.connection.id] }
    }

    private func entries(_ fetch: Fetch) -> [AppTool] {
        fetch.tools.map { tool in
            let schema = tool.inputSchema.flatMap { Self.object($0) }
            return AppTool(key: fetch.key, tool: tool.name, app: fetch.connection.name, summary: AppTool.summary(of: tool.description),
                           required: AppTool.required(in: schema), schema: tool.inputSchema,
                           runsWithoutAsking: Self.runsWithoutAsking(tool, in: fetch.connection))
        }
    }

    /// Whether a direct or custom tool runs without asking. A custom server's hints are not trusted: its tools ask unless the user
    /// allowed that tool. A direct app's read-only hint counts, and so does a name that only reads.
    static func runsWithoutAsking(_ tool: MCPTool, in connection: Connection) -> Bool {
        guard connection.route == .direct else { return connection.allowedTools.contains(tool.name) }
        return ComposioActions.directToolRunsWithoutAsking(name: tool.name, readOnlyHint: tool.readOnlyHint, destructiveHint: tool.destructiveHint,
                                                          allowed: connection.allowedTools)
    }

    private func search(_ arguments: [String: Any]) async -> (text: String, isError: Bool) {
        guard let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return ("query is required: say what you want to do.", true)
        }
        let limit = min(max((arguments["limit"] as? Int) ?? Self.defaultLimit, 1), Self.maximumLimit)
        let fetches = await fetchAll()
        let index = AppToolIndex(tools: fetches.flatMap(entries))
        let local = index.search(query, limit: limit).map(\.tool)
        var remote: [AppTool] = []
        var offered: [(slug: String, name: String)] = []
        if let composio, composio.isSignedIn, let found = await composioSearch(query) {
            remote = found.tools
            offered = found.notConnected
        }
        var merged: [AppTool] = []
        var a = local[...], b = remote[...]
        while merged.count < limit, !(a.isEmpty && b.isEmpty) {
            if let next = a.popFirst() { merged.append(next) }
            if merged.count < limit, let next = b.popFirst() { merged.append(next) }
        }
        var answer: [String: Any] = ["tools": merged.map(Self.json)]
        let unreachable = fetches.compactMap { fetch in fetch.failure.map { ["app": fetch.connection.name, "problem": "\(fetch.connection.name) could not be reached: \($0)"] } }
        if !unreachable.isEmpty { answer["unreachable"] = unreachable }
        var notes: [String] = []
        if merged.isEmpty {
            notes.append(connectedAppNames().isEmpty
                ? "No app is connected. The user connects apps in Settings → Connect apps."
                : "No connected app can do that.")
        }
        if !unreachable.isEmpty { notes.append("Could not reach " + unreachable.compactMap { $0["app"] }.joined(separator: ", ") + ", so its tools are not listed.") }
        if let suggestion = suggestion(for: query, offered: offered, found: !merged.isEmpty) {
            answer["connect"] = ["app": suggestion.slug, "name": suggestion.name, "route": suggestion.route]
            notes.append("\(suggestion.name) is not connected. The user can connect it in Settings → Connect apps, or with the Connect \(suggestion.name) link under this call.")
        }
        if calendarHint, Self.asksForCalendar(query), !hasCalendarApp() {
            // A server without a Calendar app (Windows, Linux) reaches calendars only through a connected calendar app.
            notes.append("No calendar is connected. The user connects Google Calendar or Outlook in Settings → Connect apps.")
            if answer["connect"] == nil, let entry = catalog.entry("googlecalendar") {
                answer["connect"] = ["app": entry.slug, "name": entry.name, "route": connections.effectiveRoute(of: entry.slug).rawValue]
            }
        }
        if !notes.isEmpty { answer["message"] = notes.joined(separator: " ") }
        return (Self.text(answer), false)
    }

    /// A catalogue app the request names that is not connected: its slug, name and how it connects.
    private func suggestion(for query: String, offered: [(slug: String, name: String)], found: Bool) -> (slug: String, name: String, route: String)? {
        let connected = Set(connectedAppSlugs())
        func result(_ entry: ComposioCatalog.Entry) -> (String, String, String) {
            (entry.slug, entry.name, connections.effectiveRoute(of: entry.slug).rawValue)
        }
        let words = query.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        var phrases = words
        if words.count > 1 { phrases += zip(words, words.dropFirst()).map { "\($0) \($1)" } }
        for phrase in phrases.sorted(by: { $0.count > $1.count }) where phrase.count > 2 {
            let match = catalog.search(phrase, limit: 3).first {
                $0.name.lowercased() == phrase || $0.slug.lowercased() == phrase.replacingOccurrences(of: " ", with: "_")
            }
            guard let match, !connected.contains(match.slug.lowercased()) else { continue }
            if found, !match.isPicked { continue }
            return result(match)
        }
        for item in offered where !connected.contains(item.slug) {
            if let entry = catalog.entry(item.slug) { return result(entry) }
        }
        return nil
    }

    private static let calendarWords: Set<String> = ["calendar", "calendars", "event", "events", "agenda", "schedule", "meeting", "meetings"]

    private static func asksForCalendar(_ query: String) -> Bool {
        let words = query.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        return words.contains { calendarWords.contains($0) }
    }

    private func hasCalendarApp() -> Bool {
        !Set(connectedAppSlugs()).isDisjoint(with: ["googlecalendar", "outlook"])
    }

    private func connectedAppSlugs() -> [String] {
        activeConnections().compactMap { $0.app?.lowercased() } + composioConnectedSlugs().map { $0.lowercased() }
    }

    // MARK: Composio

    private struct ComposioFound { var tools: [AppTool]; var notConnected: [(slug: String, name: String)] }

    /// Asks Composio's `COMPOSIO_SEARCH_TOOLS` and returns what it found as `composio/<SLUG>`. Only called while signed in. A tool of an
    /// app the user has not connected there is left out and offered as an app to connect.
    private func composioSearch(_ query: String) async -> ComposioFound? {
        guard let composio, composio.isSignedIn,
              let payload = try? await composioPayload(composio, "COMPOSIO_SEARCH_TOOLS", ["queries": [["use_case": query]]]) else { return nil }
        let schemas = payload["tool_schemas"] as? [String: Any] ?? [:]
        var slugs: [String] = []
        for result in payload["results"] as? [[String: Any]] ?? [] {
            for key in ["primary_tool_slugs", "related_tool_slugs"] {
                for slug in result[key] as? [String] ?? [] where !slugs.contains(slug) { slugs.append(slug) }
            }
        }
        for slug in schemas.keys.sorted() where !slugs.contains(slug) { slugs.append(slug) }
        var inactive: [String: String] = [:]
        for status in payload["toolkit_connection_statuses"] as? [[String: Any]] ?? [] {
            if let toolkit = (status["toolkit"] as? String)?.lowercased(), status["has_active_connection"] as? Bool == false { inactive[toolkit] = toolkit }
        }
        var tools: [AppTool] = []
        var notConnected: [(String, String)] = []
        for slug in slugs {
            let schema = schemas[slug] as? [String: Any]
            let toolkit = ((schema?["toolkit"] as? String) ?? slug.split(separator: "_").first.map(String.init) ?? "composio").lowercased()
            if inactive[toolkit] != nil {
                if !notConnected.contains(where: { $0.0 == toolkit }) { notConnected.append((toolkit, catalog.name(of: toolkit))) }
                continue
            }
            let input = schema?["input_schema"] as? [String: Any] ?? schema?["inputSchema"] as? [String: Any]
            tools.append(AppTool(key: Self.composioKey, tool: slug, app: catalog.name(of: toolkit),
                                 summary: AppTool.summary(of: schema?["description"] as? String), required: AppTool.required(in: input),
                                 schema: input.flatMap(Self.text), runsWithoutAsking: ComposioActions.runsWithoutAsking(slug: slug)))
        }
        return ComposioFound(tools: tools, notConnected: notConnected)
    }

    /// One Composio tool call through the credential IronPet holds, and the JSON its text content carries (the `data` object when there is one).
    private func composioPayload(_ composio: ComposioAPI, _ tool: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let answer = try await composio.mcpRequest("tools/call", ["name": tool, "arguments": arguments])
        guard let result = answer["result"] as? [String: Any] else {
            throw ConnectionsAPI.Failure(message: (answer["error"] as? [String: Any])?["message"] as? String ?? "Composio could not run \(tool).")
        }
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        if result["isError"] as? Bool == true { throw ConnectionsAPI.Failure(message: text.isEmpty ? "Composio could not run \(tool)." : text) }
        guard let object = Self.object(text) else { return ["text": text] }
        return object["data"] as? [String: Any] ?? object
    }

    private func composioSchema(_ slug: String, _ composio: ComposioAPI) async throws -> [String: Any]? {
        if let known = composioSchemas[slug], now().timeIntervalSince(known.fetched) < Self.refreshAfter { return known.schema }
        let payload = try await composioPayload(composio, "COMPOSIO_GET_TOOL_SCHEMAS", ["tool_slugs": [slug]])
        let entry = (payload["tool_schemas"] as? [String: Any])?[slug] as? [String: Any]
        composioSchemas[slug] = (entry, now())
        return entry
    }

    // MARK: apps_describe

    private enum Target {
        case composio(slug: String)
        case connection(key: String, connection: Connection, tool: String)
    }

    private func target(_ name: String) -> (Target?, String?) {
        guard let slash = name.firstIndex(of: "/"), slash != name.startIndex, name.index(after: slash) != name.endIndex else {
            return (nil, "\(name) is not a tool name. Use `app/tool`, as apps_search shows.")
        }
        let key = String(name[..<slash]), tool = String(name[name.index(after: slash)...])
        if key == Self.composioKey {
            guard let composio, composio.isSignedIn else { return (nil, "composio is not connected. Use apps_search to see the connected apps.") }
            return (.composio(slug: tool), nil)
        }
        guard let found = keys().first(where: { $0.key == key }) else {
            return (nil, "\(key) is not connected. Use apps_search to see the connected apps.")
        }
        return (.connection(key: key, connection: found.connection, tool: tool), nil)
    }

    private func describe(_ arguments: [String: Any]) async -> (text: String, isError: Bool) {
        guard let name = arguments["tool"] as? String, !name.isEmpty else { return ("tool is required, as `app/tool`.", true) }
        let (target, problem) = target(name)
        guard let target else { return (problem ?? "Unknown tool.", true) }
        switch target {
        case .composio(let slug):
            guard let composio else { return ("composio is not connected.", true) }
            do {
                guard let entry = try await composioSchema(slug, composio) else { return ("Composio has no tool \(slug).", true) }
                return (Self.text(["tool": name, "app": catalog.name(of: ((entry["toolkit"] as? String) ?? "composio").lowercased()),
                                   "description": entry["description"] as? String ?? "",
                                   "runsWithoutAsking": ComposioActions.runsWithoutAsking(slug: slug),
                                   "inputSchema": entry["input_schema"] ?? entry["inputSchema"] ?? [String: Any]()] as [String: Any]), false)
            } catch {
                return (error.localizedDescription, true)
            }
        case .connection(let key, let connection, let tool):
            do {
                let tools = try await connections.tools(of: connection.id, confirmed: true)
                guard let found = tools.first(where: { $0.name == tool }) else { return ("\(connection.name) has no tool \(tool). Use apps_search.", true) }
                let entry = entries(Fetch(key: key, connection: connection, tools: [found], failure: nil))[0]
                return (Self.text(["tool": name, "app": connection.name, "description": found.description ?? "",
                                   "runsWithoutAsking": entry.runsWithoutAsking,
                                   "inputSchema": found.inputSchema.flatMap(Self.object) ?? [String: Any]()] as [String: Any]), false)
            } catch {
                return ("\(connection.name) could not be reached: \(error.localizedDescription)", true)
            }
        }
    }

    // MARK: apps_call

    private func run(_ arguments: [String: Any], caller: String?, agent: String?) async -> (text: String, isError: Bool) {
        sweepCursors()
        if let cursor = arguments["cursor"] as? String, !cursor.isEmpty { return nextPart(cursor) }
        guard let name = arguments["tool"] as? String, !name.isEmpty else { return ("tool is required, as `app/tool`.", true) }
        let toolArguments = arguments["arguments"] as? [String: Any] ?? [:]
        let fields = (arguments["fields"] as? [String]) ?? []
        let (target, problem) = target(name)
        guard let target else { return (problem ?? "Unknown tool.", true) }
        let outcome: (text: String, isError: Bool)
        switch target {
        case .composio(let slug): outcome = await runComposio(name, slug, toolArguments, caller: caller, agent: agent)
        case .connection(_, let connection, let tool): outcome = await runConnection(name, connection, tool, toolArguments, caller: caller, agent: agent)
        }
        if outcome.isError || outcome.text == Self.declined { return outcome }
        return cut(Self.keep(fields, in: outcome.text))
    }

    static let declined = "The user declined, so nothing was run."

    private func runConnection(_ name: String, _ connection: Connection, _ tool: String, _ arguments: [String: Any], caller: String?,
                               agent: String?) async -> (text: String, isError: Bool) {
        let tools: [MCPTool]
        do { tools = try await connections.tools(of: connection.id, confirmed: true) }
        catch { return ("\(connection.name) could not be reached: \(error.localizedDescription)", true) }
        guard let found = tools.first(where: { $0.name == tool }) else { return ("\(connection.name) has no tool \(tool). Use apps_search.", true) }
        if let schema = found.inputSchema.flatMap(Self.object) {
            let problems = SchemaCheck.problems(arguments, schema: schema)
            if !problems.isEmpty { return ("Not run. " + problems.joined(separator: "; ") + ". Nothing was sent to \(connection.name).", true) }
        }
        if !Self.runsWithoutAsking(found, in: connection) {
            let decision = await approver.ask(title: "Run \(tool) in \(connection.name)?", detail: Self.detail(arguments), caller: caller, agent: agent, offerAlways: true)
            guard decision.allow else { return (Self.declined, false) }
            if decision.always { connections.allow(tool, in: connection.id) }
        }
        do {
            let result = try await connections.call(tool, arguments, on: connection.id, confirmed: true)
            return (result.text, result.isError)
        } catch {
            return ("\(connection.name) could not run \(tool): \(error.localizedDescription)", true)
        }
    }

    private func runComposio(_ name: String, _ slug: String, _ arguments: [String: Any], caller: String?, agent: String?) async -> (text: String, isError: Bool) {
        guard let composio else { return ("composio is not connected.", true) }
        do {
            if let entry = try? await composioSchema(slug, composio), let schema = (entry["input_schema"] ?? entry["inputSchema"]) as? [String: Any] {
                let problems = SchemaCheck.problems(arguments, schema: schema)
                if !problems.isEmpty { return ("Not run. " + problems.joined(separator: "; ") + ". Nothing was sent to Composio.", true) }
            }
            if !ComposioActions.runsWithoutAsking(slug: slug) {
                let decision = await approver.ask(title: "Run \(slug) (\(Self.composioApp(slug))) in Composio?", detail: Self.detail(arguments), caller: caller, agent: agent, offerAlways: false)
                guard decision.allow else { return (Self.declined, false) }
            }
            let answer = try await composio.mcpRequest("tools/call", ["name": ComposioActions.executeTool,
                                                                       "arguments": ["tools": [["tool_slug": slug, "arguments": arguments]]]])
            guard let result = answer["result"] as? [String: Any] else {
                return ((answer["error"] as? [String: Any])?["message"] as? String ?? "Composio could not run \(slug).", true)
            }
            let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            return (text, result["isError"] as? Bool == true)
        } catch {
            return (error.localizedDescription, true)
        }
    }

    // MARK: Results

    /// Keeps only `fields` of a JSON result. A result that is not JSON, or no fields, passes unchanged.
    static func keep(_ fields: [String], in text: String) -> String { AppsAnswer.keep(fields, in: text) }

    /// The first `sizeLimit` characters, with a cursor for the rest.
    private func cut(_ text: String) -> (text: String, isError: Bool) {
        let characters = Array(text)
        guard characters.count > Self.sizeLimit else { return (text, false) }
        let id = UUID().uuidString.lowercased()
        cursors[id] = (characters, Self.sizeLimit, now())
        return (Self.text(["result": String(characters[..<Self.sizeLimit]), "cursor": id, "remaining": characters.count - Self.sizeLimit] as [String: Any]), false)
    }

    private func nextPart(_ cursor: String) -> (text: String, isError: Bool) {
        guard let held = cursors[cursor] else { return ("That cursor has expired. Run the tool again.", true) }
        let end = min(held.offset + Self.sizeLimit, held.text.count)
        var answer: [String: Any] = ["result": String(held.text[held.offset..<end])]
        if end < held.text.count {
            cursors[cursor] = (held.text, end, held.created)
            answer["cursor"] = cursor
            answer["remaining"] = held.text.count - end
        } else {
            cursors[cursor] = nil
        }
        return (Self.text(answer), false)
    }

    private func sweepCursors() {
        let limit = now().addingTimeInterval(-Self.cursorLifetime)
        cursors = cursors.filter { $0.value.created > limit }
    }

    // MARK: JSON

    private static func json(_ tool: AppTool) -> [String: Any] {
        var entry: [String: Any] = ["tool": tool.name, "app": tool.app, "summary": tool.summary, "runsWithoutAsking": tool.runsWithoutAsking]
        entry["required"] = tool.required.map { ["name": $0.name, "type": $0.type] }
        return entry
    }

    /// The app a Composio slug belongs to: `GMAIL_SEND_EMAIL` is Gmail.
    private static func composioApp(_ slug: String) -> String {
        (slug.split(separator: "_").first.map(String.init) ?? slug).capitalized
    }

    private static func detail(_ arguments: [String: Any]) -> String {
        guard !arguments.isEmpty else { return "No arguments." }
        let shown = text(arguments)
        let limit = 4000
        guard shown.count > limit else { return shown }
        return String(shown.prefix(limit)) + "\n... \(shown.count - limit) more characters not shown."
    }

    static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    static func text(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
