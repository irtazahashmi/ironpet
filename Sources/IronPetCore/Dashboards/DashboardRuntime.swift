import Foundation
import IronPetKit
import QuickJS
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs a dashboard's script and turns what it builds into a tree of native components.
///
/// A dashboard is a script in the shape of a Herdr mod: it default-exports a view built from IronPet's components and reacts to
/// clicks.
///
/// ```js
/// import { Column, Stat, Button } from "ironpet";
/// export default {
///   view(ctx) {                       // ctx.data is the dashboard's saved state
///     return Column([
///       Stat({ label: "Inbox", value: String(ironpet.inbox().length) }),
///       Button({ label: "Ask the pet", onClick: () => ironpet.prompt("What is in my inbox?") }),
///     ]);
///   },
///   count(ctx) { return ironpet.inbox().length; },   // optional: the number on the sidebar icon
/// };
/// ```
///
/// The script is not trusted. It runs in a fresh QuickJS context for each render and each click, with no `fetch`, files, processes,
/// timers or modules. Everything it can reach goes through `ironpet.*`, and each call checks the capabilities the user approved:
/// - `ironpet.run(cmd, args)` needs `run:<command line prefix>`, and runs without a shell.
/// - `Terminal({command})` needs `terminal:<command prefix>`, compared word by word. Without it the node says so and nothing runs.
/// - `ironpet.fetch(url, options)` needs `network:<host>`.
/// - `ironpet.inbox()`, `alerts()`, `agents()`, `notifications()`, `journal()`, `time()`, `automations()` and `meetings()` need `read:<name>`.
///   `ironpet.memorySearch(query)` needs `read:memory` and `screenSearch(query)` needs `read:screen`; `ironpet.inboxDone(id)`, `inboxRemove(id)`, `inboxAdd({...})` and `inboxEdit(id, {...})` need `write:inbox`; `alertDismiss(id)` needs `write:alerts`; `notificationRead(id)` needs `write:notifications`; `agentFocus(id)` and `agentAcknowledge(id)` need `write:agents`.
/// - `ironpet.prompt(text)` needs `prompt`.
/// - `ironpet.setData(patch)`, `open(url)`, `openFile(path)` and `openChat()` need nothing. The last three act only on a click.
/// A call that is not approved throws, and the script's error is shown on the dashboard. Nothing undeclared runs.
package enum DashboardRuntime {
    package static let memoryLimit = 32 * 1024 * 1024
    package static let maxHostCalls = 30
    package static let maxEffects = 10
    package static let maxScriptBytes = DashboardValidator.maxScriptBytes
    package static let maxTreeBytes = 512 * 1024
    package static let maxFetchBytes = 1024 * 1024
    package static let renderDeadline: TimeInterval = 15
    package static let clickDeadline: TimeInterval = 45
    /// The limit for each step of a class dashboard's instance: a render, a handler, a timer callback and each async continuation.
    package static let stepDeadline: TimeInterval = 15
    package static let minTimerMilliseconds = 1000
    package static let maxTimers = 50

    /// What a script may reach. A dashboard has what the user approved. A chat widget, the script an agent attaches to a chat message,
    /// has no capability at all: it draws data, keeps its own state and can ask for a prompt or a link. The profile only removes things.
    package enum Profile: Equatable {
        case dashboard
        case chatWidget
    }

    package struct Failure: Error, LocalizedError, Equatable {
        package init(message: String) { self.message = message }
        package let message: String
        package var errorDescription: String? { message }
    }

    /// What a click asks the host to do after the script returned. Only `prompt` and `open*` exist; data changes are in `patch`.
    package struct Effect: Equatable {
        package init(kind: String, value: String? = nil) {
            self.kind = kind
            self.value = value
        }

        /// `prompt`, `open` (a link), `file` or `chat`.
        package var kind: String
        package var value: String?
    }

    package struct Rendered: Equatable {
        package var root: DashboardNode
        /// What the script's `count` returned, when it has one.
        package var count: Int?
        package var logs: [String]
        /// What a class dashboard's `canGoBack()` returned after this render. False for an object-form dashboard and for a class without it.
        package var canGoBack = false
    }

    package struct Clicked {
        /// Keys to set on the saved state. A null value removes the key.
        package var patch: [String: Any]
        package var effects: [Effect]
        package var logs: [String]
    }

    /// What the host gives a script. Replaced in tests.
    package struct Host {
        package init(run: @escaping (_ command: String, _ args: [String], _ timeout: TimeInterval) -> CommandResult = { _, _, _ in CommandResult(spawnError: "not available") },
                     fetch: @escaping (_ url: URL, _ method: String, _ headers: [String: String], _ body: String?, _ timeout: TimeInterval) -> FetchResult = { _, _, _, _, _ in FetchResult(error: "not available") },
                     read: @escaping (_ name: String) -> Any = { _ in [] },
                     search: @escaping (_ name: String, _ query: String) -> Any = { _, _ in [] },
                     write: @escaping (_ op: String, _ id: String) -> String? = { _, _ in "not available" },
                     change: @escaping (_ op: String, _ id: String, _ fields: [String: Any]) throws -> Any = { _, _, _ in throw Failure(message: "not available") },
                     confirm: @escaping (_ text: String) -> Bool = { _ in false },
                     runWithInput: @escaping (_ command: String, _ args: [String], _ timeout: TimeInterval, _ stdin: Data) -> CommandResult = { _, _, _, _ in CommandResult(spawnError: "not available") },
                     takeSecret: @escaping (_ handle: String) -> String? = { _ in nil }) {
            self.run = run
            self.runWithInput = runWithInput
            self.takeSecret = takeSecret
            self.fetch = fetch
            self.read = read
            self.search = search
            self.write = write
            self.change = change
            self.confirm = confirm
        }

        package var run: (_ command: String, _ args: [String], _ timeout: TimeInterval) -> CommandResult
        /// Like `run`, with `stdin` written to the command's input, which is then closed.
        package var runWithInput: (_ command: String, _ args: [String], _ timeout: TimeInterval, _ stdin: Data) -> CommandResult
        /// The text a `SecureField` handle names, once. Nil when the handle was used, expired or is not this dashboard's.
        package var takeSecret: (_ handle: String) -> String?
        package var fetch: (_ url: URL, _ method: String, _ headers: [String: String], _ body: String?, _ timeout: TimeInterval) -> FetchResult
        /// The JSON-compatible value of one of `DashboardCapabilities.readable`.
        package var read: (_ name: String) -> Any
        /// The hits of `memory` or `screen` for a search text.
        package var search: (_ name: String, _ query: String) -> Any
        /// `inboxDone` or `inboxRemove` on an item. Returns a problem, or nil when it worked.
        package var write: (_ op: String, _ id: String) -> String?
        /// The other changes: `inboxAdd` (empty id), `inboxEdit`, `alertDismiss`, `notificationRead`, `agentFocus` and `agentAcknowledge`.
        /// `fields` is the object the script passed. Returns the JSON-compatible result, or throws the problem to show.
        package var change: (_ op: String, _ id: String, _ fields: [String: Any]) throws -> Any
        /// Asks the person to confirm `text` and blocks until they answer. False when they decline, or when nobody can answer.
        package var confirm: (_ text: String) -> Bool

        /// Runs commands for real, with no shell: `/usr/bin/env <command> <args>`.
        package static func system(spawner: ProcessSpawner, read: @escaping (String) -> Any,
                                      search: @escaping (String, String) -> Any = { _, _ in [] }, write: @escaping (String, String) -> String?,
                                      change: @escaping (String, String, [String: Any]) throws -> Any = { _, _, _ in throw Failure(message: "not available") }) -> Host {
            Host(run: { command, args, timeout in
                CommandRunner.runBlocking(executable: "/usr/bin/env", arguments: [command] + args, spawner: spawner, timeout: timeout,
                                          environment: CommandRunner.defaultEnvironment(), stdin: nil, maxBytes: CommandRunner.maxOutput)
            }, fetch: { url, method, headers, body, timeout in
                DashboardRuntime.fetchBlocking(url: url, method: method, headers: headers, body: body, timeout: timeout)
            }, read: read, search: search, write: write, change: change, runWithInput: { command, args, timeout, data in
                CommandRunner.runBlocking(executable: "/usr/bin/env", arguments: [command] + args, spawner: spawner, timeout: timeout,
                                          environment: CommandRunner.defaultEnvironment(), stdin: data, maxBytes: CommandRunner.maxOutput)
            })
        }
    }

    package struct FetchResult: Equatable {
        package init(status: Int? = nil, body: String = "", truncated: Bool = false, error: String? = nil) {
            self.status = status
            self.body = body
            self.truncated = truncated
            self.error = error
        }

        package var status: Int?
        package var body: String
        package var truncated: Bool
        package var error: String?
    }

    // MARK: Entry points

    /// Builds the view from `data`. `allowed` is the set of capability tokens the user approved.
    package static func render(script: String, data: [String: Any], allowed: Set<String>, host: Host,
                               deadline: TimeInterval = renderDeadline, profile: Profile = .dashboard) async throws -> Rendered {
        try await onScriptThread { try renderBlocking(script: script, data: data, allowed: allowed, host: host, deadline: deadline, profile: profile) }
    }

    /// Builds the view again, then runs the handler `handler` the view named, and returns what it asked for.
    package static func click(script: String, data: [String: Any], allowed: Set<String>, host: Host, handler: String, value: String? = nil,
                              secret: String? = nil, deadline: TimeInterval = clickDeadline, profile: Profile = .dashboard) async throws -> Clicked {
        try await onScriptThread { try clickBlocking(script: script, data: data, allowed: allowed, host: host, handler: handler, value: value, secret: secret, deadline: deadline, profile: profile) }
    }

    /// Checks that the script parses and has a default export with a `view`. Nothing else runs.
    package static func check(_ script: String, profile: Profile = .dashboard) -> String? {
        do {
            return try onScriptStackSync {
                let sandbox = try Sandbox(script: script, data: [:], allowed: [], host: Host(), deadline: 2, effectsEnabled: false, profile: profile)
                _ = sandbox
                return nil as String?
            }
        } catch {
            return error.localizedDescription
        }
    }

    /// Whether the script's default export is a class that extends `Dashboard`. A script that does not load is not.
    package static func isClass(_ script: String) async -> Bool {
        (try? await onScriptThread {
            try Sandbox(script: script, data: [:], allowed: [], host: Host(), deadline: 2, effectsEnabled: false).isClass
        }) ?? false
    }

    package static func renderBlocking(script: String, data: [String: Any], allowed: Set<String>, host: Host, deadline: TimeInterval,
                                       profile: Profile = .dashboard) throws -> Rendered {
        let sandbox = try Sandbox(script: script, data: data, allowed: allowed, host: host, deadline: deadline, effectsEnabled: false, profile: profile)
        let text = try sandbox.evaluate("__render()")
        return try decodeRendered(text, logs: sandbox.logs, allowed: allowed)
    }

    package static func decodeRendered(_ text: String, logs: [String], allowed: Set<String>) throws -> Rendered {
        guard text.utf8.count <= maxTreeBytes else { throw Failure(message: "the view is larger than \(maxTreeBytes / 1024) KiB") }
        guard let decoded = try? JSONDecoder().decode(RenderedText.self, from: Data(text.utf8)) else {
            throw Failure(message: "the view returned something that is not a component")
        }
        let root = decoded.tree
        let reported = decoded.count.flatMap { $0.isFinite ? Int($0) : nil }
        return Rendered(root: sanitizingTooltips(verifyingTerminals(root, allowed: allowed)), count: reported, logs: logs, canGoBack: decoded.canGoBack ?? false)
    }

    /// What `__render()` returns: the tree and the two numbers beside it. A wrong type for `count` or `canGoBack` reads as absent.
    private struct RenderedText: Decodable {
        var tree: DashboardNode
        var count: Double?
        var canGoBack: Bool?

        enum Keys: String, CodingKey { case tree, count, canGoBack }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            tree = try container.decode(DashboardNode.self, forKey: .tree)
            count = try? container.decode(Double.self, forKey: .count)
            canGoBack = try? container.decode(Bool.self, forKey: .canGoBack)
        }
    }

    package static func clickBlocking(script: String, data: [String: Any], allowed: Set<String>, host: Host, handler: String, value: String? = nil, secret: String? = nil, deadline: TimeInterval,
                                      profile: Profile = .dashboard) throws -> Clicked {
        // The view runs first, as it does for a render, with no effects and no inbox changes. Only the handler may act.
        let sandbox = try Sandbox(script: script, data: data, allowed: allowed, host: host, deadline: deadline, effectsEnabled: false, profile: profile)
        _ = try sandbox.evaluate("__render()")
        sandbox.enableEffects()
        _ = try sandbox.evaluate("(__effects.length = 0, __patch = {}, 'ok')")
        _ = try sandbox.evaluate(clickCall(handler: handler, value: value, secret: secret))
        // An async handler finishes in the jobs that run after `__click` returns, so what it did is read in a second step.
        let text = try sandbox.evaluate("__outcome()")
        return try decodeClicked(text, logs: sandbox.logs)
    }

    package static func decodeClicked(_ text: String, logs: [String]) throws -> Clicked {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { throw Failure(message: "the handler returned nothing") }
        let patch = object["patch"] as? [String: Any] ?? [:]
        let effects = ((object["effects"] as? [[String: Any]]) ?? []).prefix(maxEffects).compactMap { entry -> Effect? in
            guard let kind = entry["kind"] as? String else { return nil }
            return Effect(kind: kind, value: entry["value"] as? String)
        }
        return Clicked(patch: patch, effects: Array(effects), logs: logs)
    }

    // MARK: Threads

    /// QuickJS limits recursion to 1 MiB below the stack pointer of the thread that made the runtime, and Swift concurrency threads
    /// have less, so every runtime lives on a thread with a larger stack.
    private static let stackBytes = 8 * 1024 * 1024

    private static func onScriptThread<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                do { continuation.resume(returning: try body()) } catch { continuation.resume(throwing: error) }
            }
            thread.stackSize = stackBytes
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    private static func onScriptStackSync<T>(_ body: @escaping () throws -> T) throws -> T {
        var result: Result<T, Error>?
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            result = Result { try body() }
            done.signal()
        }
        thread.stackSize = stackBytes
        thread.start()
        done.wait()
        return try result!.get()
    }

    /// The call that runs a handler. A password's handle id goes to `__clickSecret`, which only a `SecureField` handler accepts.
    package static func clickCall(handler: String, value: String?, secret: String?) -> String {
        if let secret { return "__clickSecret(\(jsonStringLiteral(handler)), \(jsonStringLiteral(secret)))" }
        return "__click(\(jsonStringLiteral(handler)), \(valueArgument(value)))"
    }

    /// The second argument of `__click`: the text of an input as a string literal, or `undefined` for a click.
    package static func valueArgument(_ value: String?) -> String { value.map(jsonStringLiteral) ?? "undefined" }

    /// Turns an engine error ("message", then "    at name (main.js:N)" lines) into "line N: message", where N is the first frame in the
    /// script. `Sandbox.rewrite` keeps the script's line numbers, so N is the line the agent wrote. An error with no frame in the
    /// script keeps its message alone.
    package static func lineMessage(_ text: String) -> String {
        var reason: [String] = []
        var line: Int?
        for raw in text.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("at ") {
                if line == nil, let range = trimmed.range(of: #"main\.js:(\d+)"#, options: .regularExpression) {
                    line = Int(trimmed[range].dropFirst("main.js:".count))
                }
            } else if !trimmed.isEmpty {
                reason.append(trimmed)
            }
        }
        var message = reason.joined(separator: " ")
        if message.hasPrefix("Error: ") { message = String(message.dropFirst(7)) }
        if message.isEmpty { message = "the script failed" }
        guard let line else { return message }
        return "line \(line): \(message)"
    }

    package static func jsonStringLiteral(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    // MARK: Capability checks

    /// Whether `commandLine` is covered by an approved `run:` token: equal to its command line, or continuing it after a space.
    package static func runAllowed(_ commandLine: String, by allowed: Set<String>) -> Bool {
        allowed.contains { token in
            guard token.hasPrefix("run:") else { return false }
            let prefix = String(token.dropFirst(4))
            return commandLine == prefix || commandLine.hasPrefix(prefix + " ")
        }
    }

    /// Whether `argv` is covered by an approved `terminal:` token: its first words equal all the words of the token's prefix. Words
    /// are compared whole, so `hc attach` allows `["hc", "attach", "t5"]` and never `["hcx", "attach"]`, `["hc", "rm"]` or `["zsh"]`.
    package static func terminalAllowed(_ argv: [String], by allowed: Set<String>) -> Bool {
        guard !argv.isEmpty else { return false }
        return allowed.contains { token in
            guard token.hasPrefix("terminal:") else { return false }
            let words = token.dropFirst("terminal:".count).split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            return !words.isEmpty && argv.count >= words.count && Array(argv.prefix(words.count)) == words
        }
    }

    /// Sets `approved` on every node from the approved tokens, whatever the script wrote. A script can return a plain object such as
    /// `{type: "terminal", command: ["zsh"], approved: true}` instead of calling `Terminal`, so the flag in the tree is never trusted.
    package static func verifyingTerminals(_ node: DashboardNode, allowed: Set<String>) -> DashboardNode {
        var node = node
        if node.type == "terminal" {
            node.approved = terminalAllowed(node.command ?? [], by: allowed)
        } else {
            node.approved = nil
        }
        // An older client draws a text field for a node with a value. A password field carries neither a value nor a change handler.
        if node.type == "securefield" {
            node.value = nil
            node.action = nil
        }
        node.children = node.children?.map { verifyingTerminals($0, allowed: allowed) }
        node.footer = node.footer?.map { verifyingTerminals($0, allowed: allowed) }
        return node
    }

    /// Keeps only what a tooltip may hold. Every `tooltip` and `tooltips` entry in the tree loses the types outside
    /// `DashboardTooltip.allowedTypes` and any tooltip nested in it, and a tooltip with nothing left is dropped.
    package static func sanitizingTooltips(_ node: DashboardNode) -> DashboardNode {
        var node = node
        node.children = node.children?.map(sanitizingTooltips)
        node.footer = node.footer?.map(sanitizingTooltips)
        if let tip = node.tooltip { node.tooltip = cleanTooltip(tip.node).map(DashboardNodeBox.init) }
        if let tips = node.tooltips {
            let cleaned = tips.map { $0.flatMap(cleanTooltip) }
            node.tooltips = cleaned.contains { $0 != nil } ? cleaned : nil
        }
        return node
    }

    private static func cleanTooltip(_ node: DashboardNode) -> DashboardNode? {
        guard DashboardTooltip.allowedTypes.contains(node.type) else { return nil }
        var node = node
        node.tooltip = nil
        node.tooltips = nil
        let isContainer = node.type == "column" || node.type == "row"
        if isContainer {
            node.children = node.children?.compactMap(cleanTooltip)
            if (node.children ?? []).isEmpty { return nil }
        } else {
            node.children = nil
        }
        return node
    }

    package static func networkAllowed(host: String, by allowed: Set<String>) -> Bool { allowed.contains("network:\(host.lowercased())") }

    /// A script's `open` target: only http and https links.
    package static func isWebLink(_ text: String) -> Bool {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }

    private static func fetchBlocking(url: URL, method: String, headers: [String: String], body: String?, timeout: TimeInterval) -> FetchResult {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body { request.httpBody = Data(body.utf8) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        // A redirect to another host would get around the approved host list, so only same-host redirects are followed.
        let session = URLSession(configuration: configuration, delegate: SameHostRedirects(), delegateQueue: nil)
        let done = DispatchSemaphore(value: 0)
        // Written by the completion handler, read only after `done` is signalled or the wait times out, and then the session is cancelled.
        nonisolated(unsafe) var result = FetchResult(error: "no answer")
        session.dataTask(with: request) { data, response, error in
            if let error { result = FetchResult(error: error.localizedDescription) } else {
                let bytes = data ?? Data()
                let capped = bytes.prefix(maxFetchBytes)
                result = FetchResult(status: (response as? HTTPURLResponse)?.statusCode, body: String(decoding: capped, as: UTF8.self), truncated: bytes.count > maxFetchBytes)
            }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + timeout + 1)
        session.invalidateAndCancel()
        return result
    }

    private final class SameHostRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable { // No state: safe to share.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let from = task.originalRequest?.url?.host?.lowercased()
            completionHandler(from != nil && request.url?.host?.lowercased() == from ? request : nil)
        }
    }

    // MARK: Sandbox

    /// The time one run of script code may take. A long-lived instance starts a new step for each render, click, timer and async continuation.
    package final class StepClock: @unchecked Sendable { // Written only on the sandbox's own thread, read by its interrupt handler there.
        var started = Date()
        var limit: TimeInterval
        init(limit: TimeInterval) { self.limit = limit }
        var isOver: Bool { Date().timeIntervalSince(started) > limit }
    }

    package final class Sandbox {
        private let runtime: JSRuntime
        private let context: JSContext
        private let clock: StepClock
        private var calls = 0
        private let allowed: Set<String>
        private let host: Host
        private let profile: Profile
        private var effectsEnabled: Bool
        package private(set) var logs: [String] = []

        package init(script: String, data: [String: Any], allowed: Set<String>, host: Host, deadline: TimeInterval, effectsEnabled: Bool,
                     minTimerMilliseconds: Int = DashboardRuntime.minTimerMilliseconds, profile: Profile = .dashboard) throws {
            self.profile = profile
            guard script.utf8.count <= DashboardRuntime.maxScriptBytes else {
                throw Failure(message: "the script is longer than \(DashboardRuntime.maxScriptBytes / 1024) KiB")
            }
            let clock = StepClock(limit: deadline)
            self.clock = clock
            self.allowed = allowed
            self.host = host
            self.effectsEnabled = effectsEnabled
            var options = JSRuntimeOptions(memoryLimit: DashboardRuntime.memoryLimit, enableStdModules: false, enableHelpers: false,
                                           interruptHandler: { clock.isOver }, flushJobsAfterEval: true)
            options.enableStdModules = false
            guard let runtime = JSRuntime(options: options), let context = runtime.createContext() else {
                throw Failure(message: "could not start the script engine")
            }
            self.runtime = runtime
            self.context = context
            installHost()
            try evaluateSource(Self.prelude, type: .module, name: "prelude.js")
            try evaluateSource("globalThis.__minTimer = \(minTimerMilliseconds);", type: .global, name: "prelude.js")
            let dataText = (try? JSONSerialization.data(withJSONObject: data)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            // The hosts an `Image` may load from. The check is here so a client never gets an address it must not request.
            let hosts = allowed.filter { $0.hasPrefix("network:") }.map { String($0.dropFirst(8)) }.sorted()
            let hostsText = (try? JSONSerialization.data(withJSONObject: hosts)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            try evaluateSource("globalThis.__hosts = JSON.parse(\(DashboardRuntime.jsonStringLiteral(hostsText)));", type: .global, name: "prelude.js")
            try evaluateSource("globalThis.__data = JSON.parse(\(DashboardRuntime.jsonStringLiteral(dataText)));", type: .global, name: "prelude.js")
            if profile == .chatWidget { try evaluateSource(Self.chatWidgetOverrides, type: .global, name: "prelude.js") }
            try evaluateSource(Self.rewrite(script), type: .global, name: "main.js")
            let kind = try evaluate("__shape()")
            if kind != "ok", kind != "class" { throw Failure(message: kind) }
            if profile == .chatWidget, kind == "class" {
                throw Failure(message: "a chat widget cannot be a class that extends Dashboard; export an object with a view(ctx) function")
            }
            isClass = kind == "class"
        }

        /// True when the script's default export is a class that extends `Dashboard`.
        package private(set) var isClass = false

        package func enableEffects(_ on: Bool = true) { effectsEnabled = on }

        /// Starts a new step: the time limit and the host call count begin again.
        package func beginStep(deadline: TimeInterval) {
            clock.started = Date()
            clock.limit = deadline
            calls = 0
        }

        package var stepOver: Bool { clock.isOver }

        private var remaining: TimeInterval { max(1, clock.limit - Date().timeIntervalSince(clock.started)) }

        /// The script's `export default` becomes an assignment, and an `import ... from "ironpet"` line is dropped: the components are
        /// globals. A script is one file with no other modules.
        static func rewrite(_ script: String) -> String {
            var lines = script.components(separatedBy: "\n")
            var exported = false
            for index in lines.indices {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("import "), trimmed.contains("\"ironpet\"") || trimmed.contains("'ironpet'") {
                    lines[index] = ""
                } else if !exported, let range = lines[index].range(of: "export default") {
                    lines[index].replaceSubrange(range, with: "globalThis.__default =")
                    exported = true
                } else if trimmed.hasPrefix("export "), let range = lines[index].range(of: "export ") {
                    lines[index].removeSubrange(range)
                }
            }
            return lines.joined(separator: "\n")
        }

        private func installHost() {
            func arg(_ context: JSContext, _ argc: Int, _ argv: UnsafeMutablePointer<JSCValue>?, _ index: Int) -> String? {
                guard let argv, index < argc else { return nil }
                return String(context, value: argv[index])
            }
            context.module("host") {
                JSModuleFunction("call", argc: 2) { [unowned self] context, _, argc, argv in
                    guard let name = arg(context, argc, argv, 0) else { return JSError.exception("call needs a name") }
                    let json = arg(context, argc, argv, 1) ?? "null"
                    let argument = (try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])) ?? NSNull()
                    return self.reply(self.handle(name, argument))
                }
                JSModuleFunction("log", argc: 1) { [unowned self] context, _, argc, argv in
                    if self.logs.joined().utf8.count < 4096, let line = arg(context, argc, argv, 0) { self.logs.append(String(line.prefix(500))) }
                    return nil
                }
            }
        }

        private func reply(_ result: Result<Any, Failure>) -> String {
            let object: [String: Any]
            switch result {
            case .success(let value): object = ["ok": true, "value": value]
            case .failure(let failure): object = ["ok": false, "error": failure.message]
            }
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])) ?? Data("{\"ok\":false,\"error\":\"bad reply\"}".utf8)
            return String(decoding: data, as: UTF8.self)
        }

        /// The `write` capability each change call needs.
        static let changeAreas = ["inboxAdd": "inbox", "inboxEdit": "inbox", "alertDismiss": "alerts", "notificationRead": "notifications",
                                  "agentFocus": "agents", "agentAcknowledge": "agents"]

        /// Checks the fields of `inboxAdd` and `inboxEdit` and trims them. Returns the problem, or nil.
        static func inboxFieldsProblem(_ fields: inout [String: Any], adding: Bool) -> String? {
            let allowedKeys: Set<String> = ["title", "notes", "due", "labels"]
            if let unknown = fields.keys.sorted().first(where: { !allowedKeys.contains($0) }) { return "an inbox item has title, notes, due and labels, not \(unknown)" }
            for key in ["title", "notes", "due"] where fields[key] != nil && !(fields[key] is String) { return "\(key) must be text" }
            if let labels = fields["labels"], !((labels as? [Any])?.allSatisfy { $0 is String } ?? false) { return "labels must be a list of text" }
            if let title = fields["title"] as? String {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return "title is empty" }
                fields["title"] = String(trimmed.prefix(200))
            } else if adding { return "inboxAdd needs a title" }
            if let notes = fields["notes"] as? String { fields["notes"] = String(notes.prefix(4000)) }
            return nil
        }

        /// One host call from the script. Everything that reaches outside the sandbox is decided here.
        private func handle(_ name: String, _ argument: Any) -> Result<Any, Failure> {
            calls += 1
            if profile == .chatWidget, let refusal = Self.chatWidgetRefusal(name) { return .failure(Failure(message: refusal)) }
            guard calls <= DashboardRuntime.maxHostCalls else { return .failure(Failure(message: "too many host calls in one run (\(DashboardRuntime.maxHostCalls))")) }
            let object = argument as? [String: Any] ?? [:]
            switch name {
            case "run":
                guard let command = object["command"] as? String, !command.isEmpty else { return .failure(Failure(message: "run needs a command")) }
                let args = (object["args"] as? [Any])?.map { "\($0)" } ?? []
                let line = ([command] + args).joined(separator: " ")
                guard DashboardRuntime.runAllowed(line, by: allowed) else {
                    return .failure(Failure(message: "the dashboard may not run \"\(line)\": it is not an approved command"))
                }
                let timeout = min(max(1, (object["timeoutSeconds"] as? Double) ?? 30), remaining)
                // An absolute path with no file behind it says so, instead of the system's "could not start" text.
                if command.hasPrefix("/"), !FileManager.default.fileExists(atPath: command) {
                    return .success(["code": NSNull(), "stdout": "", "stderr": "", "timedOut": false, "truncated": false,
                                     "error": "\(command) does not exist"] as [String: Any])
                }
                let result: CommandResult
                if let handle = object["stdin"] {
                    guard let id = handle as? String else { return .failure(Failure(message: "stdin takes the password a SecureField gave its onSubmit")) }
                    guard let text = host.takeSecret(id) else {
                        return .failure(Failure(message: "this password was already used or has expired. Ask for it again."))
                    }
                    result = host.runWithInput(command, args, timeout, Data(text.utf8))
                } else {
                    result = host.run(command, args, timeout)
                }
                return .success(["code": result.code.map { Int($0) } as Any? ?? NSNull(), "stdout": result.stdout, "stderr": result.stderr,
                                 "timedOut": result.timedOut, "truncated": result.truncated, "error": result.spawnError as Any? ?? NSNull()] as [String: Any])
            case "terminal":
                // Answers instead of failing, so a refused terminal draws a "needs approval" card and the rest of the view still renders.
                let argv = (object["command"] as? [Any])?.map { "\($0)" } ?? []
                return .success(["allowed": DashboardRuntime.terminalAllowed(argv, by: allowed)])
            case "fetch":
                guard let text = object["url"] as? String, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https", let hostName = url.host else { return .failure(Failure(message: "fetch needs an http or https URL")) }
                guard DashboardRuntime.networkAllowed(host: hostName, by: allowed) else {
                    return .failure(Failure(message: "the dashboard may not reach \(hostName): it is not an approved host"))
                }
                let method = ((object["method"] as? String) ?? "GET").uppercased()
                guard ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method) else { return .failure(Failure(message: "unsupported method \(method)")) }
                let headers = (object["headers"] as? [String: Any])?.mapValues { "\($0)" } ?? [:]
                let result = host.fetch(url, method, headers, object["body"] as? String, min(30, remaining))
                return .success(["status": result.status as Any? ?? NSNull(), "body": result.body, "truncated": result.truncated, "error": result.error as Any? ?? NSNull()] as [String: Any])
            case "read":
                guard let what = object["name"] as? String, DashboardCapabilities.readable.contains(what) else {
                    return .failure(Failure(message: "read needs one of \(DashboardCapabilities.readable.joined(separator: ", "))"))
                }
                guard allowed.contains("read:\(what)") else { return .failure(Failure(message: "the dashboard may not read \(what): it is not approved")) }
                if DashboardCapabilities.searchable.contains(what) {
                    guard let query = (object["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
                        return .failure(Failure(message: "\(what) search needs a text to look for"))
                    }
                    return .success(host.search(what, String(query.prefix(200))))
                }
                return .success(host.read(what))
            case "inboxDone", "inboxRemove":
                guard allowed.contains("write:inbox") else { return .failure(Failure(message: "the dashboard may not change the inbox: it is not approved")) }
                guard effectsEnabled else { return .failure(Failure(message: "the inbox changes only when the user clicks")) }
                guard let id = object["id"] as? String, !id.isEmpty else { return .failure(Failure(message: "\(name) needs an id")) }
                if let problem = host.write(name, id) { return .failure(Failure(message: problem)) }
                return .success(true)
            case "inboxAdd", "inboxEdit", "alertDismiss", "notificationRead", "agentFocus", "agentAcknowledge":
                let area = Self.changeAreas[name] ?? ""
                guard allowed.contains("write:\(area)") else { return .failure(Failure(message: "the dashboard may not change \(area): it is not approved")) }
                guard effectsEnabled else { return .failure(Failure(message: "IronPet data changes only when the user clicks")) }
                var id = ""
                if name != "inboxAdd" {
                    guard let given = object["id"] as? String, !given.isEmpty else { return .failure(Failure(message: "\(name) needs an id")) }
                    id = given
                }
                var fields = object["fields"] as? [String: Any] ?? [:]
                if name == "inboxAdd" || name == "inboxEdit" {
                    if let problem = Self.inboxFieldsProblem(&fields, adding: name == "inboxAdd") { return .failure(Failure(message: problem)) }
                }
                do { return .success(try host.change(name, id, fields)) } catch { return .failure(Failure(message: (error as? Failure)?.message ?? error.localizedDescription)) }
            case "prompt":
                guard allowed.contains("prompt") else { return .failure(Failure(message: "the dashboard may not prompt the pet: it is not approved")) }
                guard effectsEnabled else { return .failure(Failure(message: "a prompt is sent only when the user clicks")) }
                guard let text = object["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(Failure(message: "prompt needs text")) }
                return .success(true)
            case "open":
                guard effectsEnabled else { return .failure(Failure(message: "a link opens only when the user clicks")) }
                guard let text = object["url"] as? String, DashboardRuntime.isWebLink(text) else { return .failure(Failure(message: "open needs an http or https link")) }
                return .success(true)
            case "openFile":
                guard effectsEnabled else { return .failure(Failure(message: "a file opens only when the user clicks")) }
                guard let path = object["path"] as? String, path.hasPrefix("/") || path.hasPrefix("~") else { return .failure(Failure(message: "openFile needs an absolute path")) }
                return .success(true)
            case "confirm":
                guard let text = object["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(Failure(message: "confirm needs text")) }
                // The person may take minutes to answer. That time is not the script's.
                let began = Date()
                let answer = host.confirm(String(text.prefix(500)))
                clock.started = clock.started.addingTimeInterval(Date().timeIntervalSince(began))
                return .success(answer)
            case "openChat":
                guard effectsEnabled else { return .failure(Failure(message: "the chat opens only when the user clicks")) }
                return .success(true)
            default:
                return .failure(Failure(message: "unknown host call \(name)"))
            }
        }

        private func evaluateSource(_ source: String, type: JSContext.EvalType, name: String) throws {
            do { _ = try context.evaluate(source, options: EvalOptions(type: type, filename: name, strict: true)) }
            catch { throw Failure(message: message(for: error)) }
        }

        package func evaluate(_ expression: String) throws -> String {
            do {
                let value = try context.evaluate(expression, options: EvalOptions(type: .global, filename: "main.js", strict: true))
                guard let text = value.string else { throw Failure(message: "the script returned no text") }
                return text
            } catch let failure as Failure {
                throw failure
            } catch {
                throw Failure(message: message(for: error))
            }
        }

        /// The text of a script error. A chat widget's starts with the line of the script it came from, so the agent can fix it.
        private func message(for error: Error) -> String {
            let text = Self.describe(error)
            return profile == .chatWidget ? DashboardRuntime.lineMessage(text) : text
        }

        /// What a chat widget may not do, by host call, or nil when the call is allowed. The script's own overrides refuse most of
        /// these first; this is the check that does not depend on them.
        static func chatWidgetRefusal(_ name: String) -> String? {
            switch name {
            case "run", "terminal": return "a chat widget cannot run commands"
            case "fetch": return "a chat widget cannot use the network"
            case "read", "inboxDone", "inboxRemove", "inboxAdd", "inboxEdit", "alertDismiss", "notificationRead", "agentFocus", "agentAcknowledge":
                return "a chat widget cannot read or change IronPet data"
            case "openFile": return "a chat widget cannot open files"
            case "openChat": return "a chat widget cannot open the chat"
            case "confirm": return "a chat widget cannot ask for a confirmation"
            default: return nil
            }
        }

        /// Runs after the prelude in a chat widget. Components that reach outside the message are replaced by functions that refuse,
        /// and the calls that need a window or a timer refuse too.
        static let chatWidgetOverrides = """
            (() => {
              const refuse = (what) => () => { throw new Error(what + " is not available in a chat widget"); };
              for (const name of ["Terminal", "Web", "Sheet", "SecureField"]) globalThis[name] = refuse(name);
              const image = globalThis.Image;
              globalThis.Image = (...args) => { const node = image(...args); delete node.url; delete node.path; return node; };
              const no = (what) => () => { throw new Error("a chat widget cannot " + what); };
              ironpet.openFile = no("open files");
              ironpet.openChat = no("open the chat");
              ironpet.confirm = no("ask for a confirmation");
              __cx.timer.every = no("use timers");
              __cx.timer.after = no("use timers");
            })();
            """

        package static func describe(_ error: Error) -> String {
            switch error as? JSError {
            case .interrupted?: return "the script ran too long and was stopped"
            case .exception(let message)?: return message.contains("interrupted") ? "the script ran too long and was stopped" : message
            case .conversionFailed?: return "the script returned a value that cannot be read"
            case nil: return error.localizedDescription
            }
        }

        /// The components and `ironpet`, as globals. A handler a component names is kept by its position in the view, so the same
        /// script and data give the same ids on the next run, which is how a click finds its handler in a fresh context.
        static let prelude = """
            import { call as __call, log as __log } from "host";
            const __host = (name, arg) => {
              const r = JSON.parse(__call(name, JSON.stringify(arg === undefined ? null : arg)));
              if (!r.ok) throw new Error(r.error);
              return r.value;
            };
            globalThis.__handlers = [];
            globalThis.__patch = {};
            globalThis.__effects = [];
            const __effect = (kind, value) => { __effects.push(value === undefined ? { kind } : { kind, value }); };
            globalThis.console = { log: (...a) => __log(a.map(x => typeof x === 'string' ? x : JSON.stringify(x)).join(' ')) };
            globalThis.ironpet = {
              get data() { return globalThis.__data; },
              setData(patch) {
                for (const k of Object.keys(patch || {})) { if (patch[k] === null) { delete __data[k]; } else { __data[k] = patch[k]; } __patch[k] = patch[k]; }
              },
              run(command, args, options) {
                const call = { command, args: args || [], timeoutSeconds: options && options.timeoutSeconds };
                if (options && options.stdin !== undefined) {
                  const id = (options.stdin !== null && typeof options.stdin === "object") ? __secretIds.get(options.stdin) : undefined;
                  if (id === undefined) throw new Error("stdin takes the password a SecureField gave its onSubmit");
                  call.stdin = id;
                }
                return __host("run", call);
              },
              fetch(url, options) { const o = options || {}; return __host("fetch", { url, method: o.method, headers: o.headers, body: o.body }); },
              inbox() { return __host("read", { name: "inbox" }); },
              alerts() { return __host("read", { name: "alerts" }); },
              agents() { return __host("read", { name: "agents" }); },
              notifications() { return __host("read", { name: "notifications" }); },
              journal() { return __host("read", { name: "journal" }); },
              time() { return __host("read", { name: "time" }); },
              automations() { return __host("read", { name: "automations" }); },
              meetings() { return __host("read", { name: "meetings" }); },
              memorySearch(query) { return __host("read", { name: "memory", query: String(query === undefined ? "" : query) }); },
              screenSearch(query) { return __host("read", { name: "screen", query: String(query === undefined ? "" : query) }); },
              inboxDone(id) { return __host("inboxDone", { id }); },
              inboxRemove(id) { return __host("inboxRemove", { id }); },
              inboxAdd(fields) { return __host("inboxAdd", { fields: fields || {} }); },
              inboxEdit(id, fields) { return __host("inboxEdit", { id, fields: fields || {} }); },
              alertDismiss(id) { return __host("alertDismiss", { id }); },
              notificationRead(id) { return __host("notificationRead", { id }); },
              agentFocus(id) { return __host("agentFocus", { id }); },
              agentAcknowledge(id) { return __host("agentAcknowledge", { id }); },
              prompt(text) { __host("prompt", { text: String(text) }); __effect("prompt", String(text)); },
              open(url) { __host("open", { url: String(url) }); __effect("open", String(url)); },
              openFile(path) { __host("openFile", { path: String(path) }); __effect("file", String(path)); },
              openChat() { __host("openChat", {}); __effect("chat"); },
              confirm(text) {
                if (globalThis.__rendering) throw new Error("a confirm can be asked from a handler, not while the view is drawn");
                return Promise.resolve(__host("confirm", { text: String(text) }));
              },
            };
            const __action = (onClick) => {
              if (onClick === undefined || onClick === null) return undefined;
              let fn = onClick;
              if (typeof onClick === 'object') {
                fn = () => {
                  if (onClick.prompt !== undefined) ironpet.prompt(onClick.prompt);
                  if (onClick.open !== undefined) ironpet.open(onClick.open);
                  if (onClick.file !== undefined) ironpet.openFile(onClick.file);
                  if (onClick.chat) ironpet.openChat();
                  if (onClick.setData !== undefined) ironpet.setData(onClick.setData);
                };
              }
              if (typeof fn !== 'function') return undefined;
              __handlers.push(fn);
              return (globalThis.__generation > 0 ? "g" + globalThis.__generation : "") + "h" + (__handlers.length - 1);
            };
            const __str = (v) => (v === undefined || v === null) ? undefined : String(v);
            // A tooltip is a string, which draws as text, or a component. It is built while the view draws, right after the
            // component's own handler, so the handler ids it holds are the same in every render and in a click's fresh context.
            const __tooltip = (v) => {
              if (v === undefined || v === null) return undefined;
              if (typeof v === "string") return { type: "text", text: v };
              if (typeof v === "object") return (!Array.isArray(v) && typeof v.type === "string") ? v : undefined;
              return { type: "text", text: String(v) };
            };
            // One tooltip per entry, with null where an entry has none. Left out when none of them has one.
            const __tooltips = (list) => list.some(t => t !== undefined && t !== null) ? list.map(t => t === undefined ? null : t) : undefined;
            const __kids = (children) => (Array.isArray(children) ? children : [children]).filter(c => c !== undefined && c !== null && c !== false);
            const __key = (o) => (o !== null && typeof o === "object" && (typeof o.key === "string" || (typeof o.key === "number" && isFinite(o.key)))) ? String(o.key) : undefined;
            const __grow = (o) => (o && (o.grow === true || o.grow === false)) ? o.grow : undefined;
            // The change and submit handlers of an input get the text first and `cx` second. A click handler gets only `cx`, so
            // `__click` calls every handler as `fn(cx, value)` and this wrapper turns the arguments around. A class dashboard keeps
            // the ids of earlier renders in `__inputs`, because a person who types fast sends a character before the view with the
            // new ids has come back.
            globalThis.__inputs = {};
            // `convert` turns the string a client sends into the type the script expects. It returns undefined for a value the control
            // cannot hold (a stepper past its limit, an option that does not exist), and then no handler runs.
            const __valueAction = (handler, convert) => {
              if (typeof handler !== 'function') return undefined;
              const id = __action((cx, value) => {
                const v = convert ? convert(value) : (value === undefined ? "" : value);
                if (v !== undefined) handler(v, cx);
              });
              __inputs[id] = __handlers[__handlers.length - 1];
              return id;
            };
            // A password handle. The text is not in the context: the handle names it in the host, for one `run`. Its string forms are a placeholder.
            const __secretIds = new WeakMap();
            const __secureFns = new WeakSet();
            const __secretHandle = (id) => {
              const placeholder = () => "[password]";
              const handle = Object.freeze(Object.assign(Object.create(null), { toString: placeholder, toJSON: placeholder, valueOf: placeholder, [Symbol.toPrimitive]: placeholder }));
              __secretIds.set(handle, id);
              return handle;
            };
            const __secureAction = (handler) => {
              if (typeof handler !== 'function') return undefined;
              const id = __action((cx, handle) => { if (handle !== undefined) handler(handle, cx); });
              const fn = __handlers[__handlers.length - 1];
              __secureFns.add(fn);
              __inputs[id] = fn;
              return id;
            };
            globalThis.SecureField = (o) => {
              const s = o || {};
              return { type: "securefield", grow: __grow(s), placeholder: __str(s.placeholder), label: __str(s.button), submit: __secureAction(s.onSubmit) };
            };
            const __input = (type, o) => ({ type, grow: __grow(o), placeholder: __str(o.placeholder), value: o.value === undefined || o.value === null ? "" : String(o.value), action: __valueAction(o.onChange), submit: __valueAction(o.onSubmit) });
            // The form controls. Every value travels as a string, like a text field's. The script gets a boolean for a Toggle, a number for a
            // Stepper and a Slider, and a string for a Picker and a DatePicker.
            const __num = (v) => { if (v === undefined || v === null || v === "") return undefined; const n = Number(v); return isFinite(n) ? n : undefined; };
            const __inRange = (n, lo, hi) => n !== undefined && (lo === undefined || n >= lo) && (hi === undefined || n <= hi);
            const __isDate = (v) => {
              const m = /^(\\d{4})-(\\d{2})-(\\d{2})$/.exec(String(v));
              if (!m) return false;
              const d = new Date(Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3])));
              return d.getUTCFullYear() === Number(m[1]) && d.getUTCMonth() === Number(m[2]) - 1 && d.getUTCDate() === Number(m[3]);
            };
            globalThis.Toggle = (o) => {
              const s = o || {};
              return { type: "toggle", grow: __grow(s), label: __str(s.label), value: s.value ? "true" : "false",
                       action: __valueAction(s.onChange, (v) => v === "true" ? true : (v === "false" ? false : undefined)) };
            };
            globalThis.Picker = (o) => {
              const s = o || {};
              const options = (Array.isArray(s.options) ? s.options : []).map(String);
              return { type: "picker", grow: __grow(s), label: __str(s.label), style: s.style === "segmented" ? "segmented" : "menu", options,
                       value: s.value === undefined || s.value === null ? undefined : String(s.value),
                       action: __valueAction(s.onChange, (v) => options.includes(v) ? v : undefined) };
            };
            globalThis.DatePicker = (o) => {
              const s = o || {};
              const value = __str(s.value);
              return { type: "datepicker", grow: __grow(s), label: __str(s.label), value: value !== undefined && __isDate(value) ? value : undefined,
                       action: __valueAction(s.onChange, (v) => __isDate(v) ? String(v) : undefined) };
            };
            globalThis.Stepper = (o) => {
              const s = o || {};
              const min = __num(s.min), max = __num(s.max), step = __num(s.step);
              const stepSize = step !== undefined && step > 0 ? step : 1;
              const value = __num(s.value);
              return { type: "stepper", grow: __grow(s), label: __str(s.label), value: String(value === undefined ? (min === undefined ? 0 : min) : value),
                       min, max, step: stepSize, action: __valueAction(s.onChange, (v) => { const n = __num(v); return __inRange(n, min, max) ? n : undefined; }) };
            };
            globalThis.Slider = (o) => {
              const s = o || {};
              const min = __num(s.min) ?? 0, max = __num(s.max) ?? 100, step = __num(s.step);
              const value = __num(s.value);
              return { type: "slider", grow: __grow(s), label: __str(s.label), value: String(Math.min(max, Math.max(min, value === undefined ? min : value))),
                       min, max, step: step !== undefined && step > 0 ? step : undefined,
                       action: __valueAction(s.onChange, (v) => { const n = __num(v); return __inRange(n, min, max) ? n : undefined; }) };
            };
            // The actions of a list item. An entry without a label is skipped, and none at all leaves the key out.
            const __itemActions = (actions) => {
              if (!Array.isArray(actions)) return undefined;
              const kept = actions.filter(a => a && a.label !== undefined && a.label !== null && a.label !== "")
                .map(a => ({ label: String(a.label), tone: __str(a.tone), symbol: __str(a.symbol), action: __action(a.onClick) }));
              return kept.length > 0 ? kept : undefined;
            };
            // The check circle of a list item. Anything but an object leaves the key out.
            const __itemCheck = (c) => (c !== null && typeof c === "object" && !Array.isArray(c)) ? { checked: c.checked === true, action: __action(c.onClick) } : undefined;
            // A bad value is left out of the node, so no client has to guard against it.
            const __maxWidth = (o) => (o && typeof o.maxWidth === "number" && isFinite(o.maxWidth) && o.maxWidth > 0) ? o.maxWidth : undefined;
            const __alignSelf = (o) => (o && o.alignSelf === "center") ? "center" : undefined;
            globalThis.Column = (children, o) => ({ type: "column", tone: __str(o && o.tone), grow: __grow(o), maxWidth: __maxWidth(o), alignSelf: __alignSelf(o), children: __kids(children) });
            globalThis.Row = (children, o) => ({ type: "row", style: (o && o.scroll === true) ? "scroll" : undefined, grow: __grow(o), maxWidth: __maxWidth(o), alignSelf: __alignSelf(o), children: __kids(children) });
            globalThis.Card = (o) => ({ type: "card", grow: __grow(o), text: __str(o.title), caption: __str(o.caption), tone: __str(o.tone), badge: __str(o.badge), action: __action(o.onClick), children: __kids(o.children || []) });
            globalThis.Text = (text, o) => ({ type: "text", grow: __grow(o), text: String(text), style: __str(o && o.style), tone: __str(o && o.tone), tooltip: __tooltip(o && o.tooltip) });
            globalThis.Heading = (text) => ({ type: "text", text: String(text), style: "heading" });
            globalThis.Stat = (o) => ({ type: "stat", grow: __grow(o), label: __str(o.label), value: __str(o.value), caption: __str(o.caption), tone: __str(o.tone), tooltip: __tooltip(o.tooltip) });
            globalThis.List = (items) => ({ type: "list", children: (items || []).map(i => ({ type: "item", text: __str(i.title), caption: __str(i.caption), badge: __str(i.badge), tone: __str(i.tone), symbol: __str(i.symbol), action: __action(i.onClick), actions: __itemActions(i.actions), check: __itemCheck(i.check), tooltip: __tooltip(i.tooltip), key: __key(i) })) });
            globalThis.Table = (o) => {
              const rows = o.rows || [];
              return { type: "table", grow: __grow(o), columns: (o.columns || []).map(String), rows: rows.map(r => r.map(String)),
                       tooltips: typeof o.tooltip === "function" ? __tooltips(rows.map((r, i) => __tooltip(o.tooltip(i, r)))) : undefined };
            };
            // A point is a number or `{value, label, tooltip}`. The labels come from the points when `labels` is not given. A point's own
            // tooltip wins over the `tooltip(index, value)` function.
            globalThis.Chart = (o) => {
              const pts = (o.points || []).map(p => (p !== null && typeof p === "object") ? p : { value: p });
              const values = pts.map(p => Number(p.value));
              const named = pts.some(p => p.label !== undefined && p.label !== null);
              return { type: "chart", grow: __grow(o), text: __str(o.title), chart: o.kind === "bar" ? "bar" : "line", points: values,
                       labels: o.labels ? o.labels.map(String) : (named ? pts.map(p => p.label === undefined || p.label === null ? "" : String(p.label)) : undefined),
                       tone: __str(o.tone),
                       tooltips: __tooltips(pts.map((p, i) => p.tooltip !== undefined && p.tooltip !== null ? __tooltip(p.tooltip)
                         : (typeof o.tooltip === "function" ? __tooltip(o.tooltip(i, values[i])) : undefined))) };
            };
            globalThis.Button = (o) => ({ type: "button", grow: __grow(o), label: __str(o.label), symbol: __str(o.symbol), tone: __str(o.tone), action: __action(o.onClick), tooltip: __tooltip(o.tooltip) });
            globalThis.TextField = (o) => {
              const s = o || {};
              const node = __input("textfield", s);
              // `lines` makes the field multiline: a whole number from 1 to 20. Anything else leaves a one-line field. Search ignores it.
              if (typeof s.lines === "number" && isFinite(s.lines) && s.lines >= 1) node.lines = Math.min(20, Math.floor(s.lines));
              return node;
            };
            globalThis.Search = (o) => __input("search", o || {});
            globalThis.Markdown = (arg) => {
              const value = (arg !== null && typeof arg === "object") ? arg.text : arg;
              return { type: "markdown", grow: (arg !== null && typeof arg === "object") ? __grow(arg) : undefined, text: value === undefined || value === null ? "" : String(value) };
            };
            globalThis.Web = (arg) => {
              const o = (arg !== null && typeof arg === "object") ? arg : { html: arg };
              const h = Number(o.height);
              return { type: "web", grow: __grow(o), html: o.html === undefined || o.html === null ? "" : String(o.html), height: (isFinite(h) && h > 0) ? h : undefined };
            };
            globalThis.Terminal = (arg) => {
              const o = (arg !== null && typeof arg === "object" && !Array.isArray(arg)) ? arg : { command: arg };
              const command = Array.isArray(o.command) ? o.command.map(String) : [];
              const h = Number(o.height);
              const ok = command.length > 0 && __host("terminal", { command }).allowed === true;
              return { type: "terminal", grow: __grow(o), command, approved: ok, height: (isFinite(h) && h > 0) ? h : undefined };
            };
            globalThis.Sheet = (o) => {
              const s = o || {};
              if (!s.open) return null;
              return { type: "sheet", text: __str(s.title), action: __action(s.onClose), children: __kids(s.children || []),
                       footer: Array.isArray(s.footer) && s.footer.length > 0 ? __kids(s.footer) : undefined };
            };
            // An address has no user name, so the host the check reads is the host a client requests.
            const __hostOf = (u) => { const m = /^https?:\\/\\/([^\\/?#@:\\\\\\s]+)(?::\\d+)?(?:[\\/?#]|$)/i.exec(u); return m ? m[1].toLowerCase() : undefined; };
            // `url` shows only for an approved host, and `path` only when it stays inside the dashboard's folder. Otherwise the node has the alt text alone.
            globalThis.Image = (o) => {
              const s = o || {};
              const node = { type: "image", grow: __grow(s), text: __str(s.alt), tone: __str(s.tone) };
              if (typeof s.symbol === "string" && /^[A-Za-z0-9.]{1,64}$/.test(s.symbol)) node.symbol = s.symbol;
              if (typeof s.url === "string") {
                const host = __hostOf(s.url);
                if (host !== undefined && __hosts.includes(host)) node.url = s.url;
              } else if (typeof s.path === "string" && s.path !== "" && !s.path.startsWith("/") && !s.path.startsWith("~") && !s.path.includes("\\\\") && !s.path.split("/").includes("..")) {
                node.path = s.path;
              }
              node.tooltip = __tooltip(s.tooltip);
              return node;
            };
            globalThis.Progress = (o) => {
              const v = o && o.value !== undefined && o.value !== null ? Number(o.value) : NaN;
              return { type: "progress", grow: __grow(o), fraction: isFinite(v) ? Math.min(1, Math.max(0, v)) : undefined, text: __str(o && o.label), tone: __str(o && o.tone) };
            };
            // Tabs show the child of the picked option. The client switches by itself and sends nothing. Children and options pair up by position.
            globalThis.Tabs = (o) => {
              const s = o || {};
              const options = (Array.isArray(s.options) ? s.options : []).map(String);
              const kids = __kids(s.children || []);
              const children = options.map((_, i) => i < kids.length ? kids[i] : { type: "column", children: [] });
              return { type: "tabs", grow: __grow(s), text: __str(s.title), options, value: __str(s.value), children };
            };
            // More shows the first `count` children (5 by default) and a button for the rest. A client toggles it by itself.
            globalThis.More = (o) => {
              const s = o || {};
              const n = Number(s.count);
              return { type: "more", grow: __grow(s), lines: (s.count !== undefined && s.count !== null && isFinite(n) && n >= 0) ? Math.floor(n) : 5, label: __str(s.label), children: __kids(s.children || []) };
            };
            // A range bar: the part from low to high is filled. Values outside min..max are clamped and a low above high is swapped.
            globalThis.Range = (o) => {
              const s = o || {};
              const num = (v) => (v === undefined || v === null || v === "" || !isFinite(Number(v))) ? undefined : Number(v);
              let min = num(s.min); let max = num(s.max);
              if (min === undefined) min = 0;
              if (max === undefined) max = 1;
              if (min > max) { const t = min; min = max; max = t; }
              const clamp = (v) => Math.min(max, Math.max(min, v));
              let lo = num(s.low); let hi = num(s.high);
              lo = clamp(lo === undefined ? min : lo);
              hi = clamp(hi === undefined ? max : hi);
              if (lo > hi) { const t = lo; lo = hi; hi = t; }
              return { type: "range", grow: __grow(s), min, max, points: [lo, hi], text: __str(s.label), caption: __str(s.caption), tone: __str(s.tone) };
            };
            globalThis.Divider = () => ({ type: "divider" });
            globalThis.Spacer = () => ({ type: "spacer" });
            // An optional `key` on a component is its identity among its siblings. A client keeps a row's state (a text field's text and
            // focus) with its key when rows are inserted above it. A key that is not a string or a number is dropped.
            for (const name of ["Column", "Row", "Card", "Text", "Stat", "Table", "Chart", "Button", "TextField", "SecureField", "Search", "Markdown", "Web", "Terminal", "Image", "Progress", "Toggle", "Picker", "DatePicker", "Stepper", "Slider", "Tabs", "More", "Range"]) {
              const build = globalThis[name];
              if (typeof build !== "function") continue;
              const optionsAt = (name === "Column" || name === "Row" || name === "Text") ? 1 : 0;
              globalThis[name] = (...args) => {
                const node = build(...args);
                const key = __key(args[optionsAt]);
                if (key !== undefined && node !== null && typeof node === "object") node.key = key;
                return node;
              };
            }
            globalThis.Dashboard = class Dashboard {
              init(ctx, cx) {}
              render(ctx) { return Column([]); }
            };
            const __isClass = () => typeof globalThis.__default === "function" && globalThis.__default.prototype instanceof Dashboard;
            globalThis.__shape = () => {
              const d = globalThis.__default;
              if (d === undefined) return "the script needs an export default: a class that extends Dashboard, a function, or an object with a view function";
              if (__isClass()) return typeof d.prototype.render === "function" ? "class" : "the dashboard class needs a render(ctx) method";
              if (typeof d === "function" || (d && typeof d.view === "function")) return "ok";
              return "the default export must be a class that extends Dashboard, a function, or an object with a view function";
            };
            globalThis.__view = () => { const d = globalThis.__default; return typeof d === "function" ? d : d.view; };
            globalThis.__dirty = false;
            globalThis.__failure = null;
            globalThis.__generation = 0;
            const __timers = [];
            const __fail = (e) => { if (globalThis.__failure === null) globalThis.__failure = String(e && e.message !== undefined ? e.message : e); };
            // A handler or callback may be async. Its rejection is the dashboard's failure.
            const __watch = (result) => { if (result && typeof result.then === "function") result.then(undefined, __fail); };
            const __addTimer = (ms, fn, repeat) => {
              if (typeof fn !== "function") throw new Error("a timer needs a function");
              if (__timers.length >= \(DashboardRuntime.maxTimers)) throw new Error("too many timers (\(DashboardRuntime.maxTimers))");
              const n = Math.max(globalThis.__minTimer, Number(ms) || 0);
              __timers.push({ due: Date.now() + n, every: repeat ? n : 0, fn });
            };
            globalThis.__cx = {
              notify() { globalThis.__dirty = true; },
              timer: {
                every(ms, fn) { __addTimer(ms, fn, true); },
                after(ms, fn) { __addTimer(ms, fn, false); },
              },
              spawn(fn) { __watch(Promise.resolve().then(() => fn(globalThis.__cx))); },
            };
            globalThis.__nextDue = () => String(__timers.reduce((least, t) => (least < 0 || t.due < least ? t.due : least), -1));
            globalThis.__runDue = () => {
              const now = Date.now();
              const due = __timers.filter(t => t.due <= now).sort((a, b) => a.due - b.due);
              for (const t of due) { if (t.every > 0) t.due = now + t.every; else __timers.splice(__timers.indexOf(t), 1); }
              for (const t of due) __watch(t.fn(__cx));
              return "ok";
            };
            globalThis.__stopTimers = () => { __timers.length = 0; return "ok"; };
            globalThis.__start = () => {
              globalThis.__instance = new globalThis.__default();
              __watch(__instance.init({ data: __data }, __cx));
              return "ok";
            };
            // The state after a step: whether `cx.notify()` ran, a failure from an async step, and when the next timer is due.
            globalThis.__status = () => {
              const dirty = globalThis.__dirty;
              globalThis.__dirty = false;
              return JSON.stringify({ dirty, failure: globalThis.__failure, next: Number(__nextDue()) });
            };
            globalThis.__rendering = false;
            // The text of the last view a class dashboard returned, with the ids of its generation.
            let __last;
            globalThis.__render = () => {
              __rendering = true;
              try { return __draw(); } finally { __rendering = false; }
            };
            const __draw = () => {
              __handlers.length = 0;
              const ctx = { data: __data };
              const cls = __isClass();
              if (cls && globalThis.__instance === undefined) throw new Error("this dashboard keeps state: open it to run it");
              if (cls) {
                globalThis.__generation += 1;
              }
              const tree = cls ? __instance.render(ctx) : __view().call(__default, ctx);
              if (tree === undefined || tree === null || typeof tree !== "object") throw new Error("the view must return a component such as Column([...])");
              let count;
              if (typeof __default === "object" && __default.count !== undefined) {
                const c = typeof __default.count === "function" ? __default.count.call(__default, ctx) : __default.count;
                if (typeof c === "number" && isFinite(c)) count = c;
              }
              const canGoBack = cls && typeof __instance.canGoBack === "function" ? !!__instance.canGoBack() : false;
              const view = { tree, count, canGoBack };
              if (!cls) return JSON.stringify(view);
              // A view that is the last one with only its handler ids renumbered is the same view: it keeps the last view's ids, so a client
              // sees no change. The handlers just registered are the ones its ids name, because they are looked up by position.
              const gen = globalThis.__generation;
              const text = JSON.stringify(view);
              // Only an `action` or `submit` field whose value is an id of this generation is renumbered. A quote inside user text is escaped
              // in the JSON, so text that looks like an id never matches.
              const relabeled = __last === undefined ? undefined : text.replace(/"(action|submit)":"g(\\d+)h/g, (m, key, n) => Number(n) === gen ? '"' + key + '":"g' + (gen - 1) + 'h' : m);
              if (relabeled !== undefined && relabeled === __last) {
                globalThis.__generation = gen - 1;
                for (const id of Object.keys(__inputs)) {
                  if (id.startsWith("g" + gen + "h")) { __inputs["g" + (gen - 1) + id.slice(("g" + gen).length)] = __inputs[id]; delete __inputs[id]; }
                }
                return __last;
              }
              __last = text;
              // Keep the input ids of the last 8 renders.
              for (const id of Object.keys(__inputs)) { if (Number(/^g(\\d+)/.exec(id)[1]) < gen - 8) delete __inputs[id]; }
              return text;
            };
            // A back gesture. A class without `back(cx)` has nothing to run.
            globalThis.__back = () => {
              if (__isClass() && globalThis.__instance !== undefined && typeof __instance.back === "function") __watch(__instance.back(__cx));
              return "ok";
            };
            globalThis.__click = (id, value) => {
              // A class dashboard's ids carry the render they came from, so a tap on an older view never runs another view's handler.
              // An input's handler may come from one of the last renders: it only stores the text.
              const text = String(id);
              const named = /^g(\\d+)h(\\d+)$/.exec(text);
              let fn;
              if (__isClass() && (!named || Number(named[1]) !== globalThis.__generation)) {
                fn = __inputs[text];
              } else {
                const index = named ? Number(named[2]) : Number(text.slice(1));
                fn = __handlers[index];
              }
              if (typeof fn !== "function") throw new Error("this button no longer exists");
              if (__secureFns.has(fn)) throw new Error("a password field sends only a password");
              __watch(fn(__cx, value));
              return "ok";
            };
            // A password submit. Only the handler of a SecureField runs, and it gets the handle in place of the text.
            globalThis.__clickSecret = (id, handleId) => {
              const text = String(id);
              const named = /^g(\\d+)h(\\d+)$/.exec(text);
              let fn;
              if (__isClass() && (!named || Number(named[1]) !== globalThis.__generation)) {
                fn = __inputs[text];
              } else {
                fn = __handlers[named ? Number(named[2]) : Number(text.slice(1))];
              }
              if (typeof fn !== "function") throw new Error("this button no longer exists");
              if (!__secureFns.has(fn)) throw new Error("this field does not take a password");
              __watch(fn(__cx, __secretHandle(String(handleId))));
              return "ok";
            };
            // What a handler did, read after the jobs of an async handler ran.
            globalThis.__outcome = () => {
              if (globalThis.__failure !== null && !__isClass()) throw new Error(globalThis.__failure);
              return JSON.stringify({ patch: __patch, effects: __effects });
            };
            """
    }
}
