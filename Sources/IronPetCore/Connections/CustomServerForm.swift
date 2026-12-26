import Foundation
#if canImport(Combine)
import Combine
#endif
import IronPetKit

/// The "Add custom server" sheet: a name and either an address with a way to sign in or a local command, a Test that shows the tools
/// the server has or the error, and a Save that stays off until the fields as they stand now passed that test. A local command asks
/// before its first run and shows the full command line. Secret values go to `ConnectionsAPI`, which keeps them in the secret store.
@MainActor
package final class CustomServerForm: ObservableObject {
    package enum Kind: String, CaseIterable, Sendable {
        case remote, command
        package var title: String { self == .remote ? "Server address" : "Local command" }
    }

    package struct EnvironmentRow: Equatable, Identifiable, Sendable {
        package var id = UUID()
        package var name = ""
        package var value = ""
        package init(name: String = "", value: String = "") { self.name = name; self.value = value }
    }

    package enum Outcome: Equatable, Sendable {
        case untested
        case testing
        case tools([MCPTool])
        case failed(String)
    }

    /// The connection being edited, or nil when adding.
    package let editing: String?
    @Published package var name = ""
    @Published package var kind: Kind = .remote
    @Published package var auth: Connection.Auth = .oauth
    @Published package var address = ""
    @Published package var token = ""
    @Published package var headerName = ""
    @Published package var headerValue = ""
    @Published package var command = ""
    /// The arguments as one line. Quotes group words that contain a space.
    @Published package var arguments = ""
    @Published package var environment: [EnvironmentRow] = []
    @Published package private(set) var outcome: Outcome = .untested
    @Published package private(set) var saving = false
    @Published package private(set) var saveError: String?
    /// The command line the user agreed to run. Changing the command or the arguments takes the agreement back.
    @Published package private(set) var confirmedCommandLine: String?

    private let connections: ConnectionsAPI
    private let browser: () -> ConnectionsAPI.Browser
    /// The fields the last finished test ran with.
    private var testedFields: String?

    package init(connections: ConnectionsAPI, browser: @escaping () -> ConnectionsAPI.Browser, editing id: String? = nil) {
        self.connections = connections
        self.browser = browser
        self.editing = id
        if let id, let draft = connections.editableDraft(id) {
            name = draft.name
            kind = draft.command == nil ? .remote : .command
            auth = draft.auth == .none && draft.command != nil ? .none : draft.auth
            address = draft.url?.absoluteString ?? ""
            token = draft.token ?? ""
            headerName = draft.headerName ?? ""
            headerValue = draft.headerValue ?? ""
            command = draft.command ?? ""
            arguments = draft.arguments.map { $0.contains(where: \.isWhitespace) ? "\"\($0)\"" : $0 }.joined(separator: " ")
            environment = draft.environment.sorted { $0.key < $1.key }.map { EnvironmentRow(name: $0.key, value: $0.value) }
        }
    }

    // MARK: What the fields mean

    package var title: String { editing == nil ? "Add custom server" : "Edit custom server" }

    /// The ways to sign in to a server with an address.
    package static let authChoices: [Connection.Auth] = [.oauth, .token, .header, .none]

    package static func title(of auth: Connection.Auth) -> String {
        switch auth {
        case .oauth: return "Browser sign-in"
        case .token: return "Token"
        case .header: return "Header"
        case .none: return "No sign-in"
        }
    }

    package var draft: ConnectionsAPI.Draft {
        let environment = Dictionary(self.environment.filter { !$0.name.trimmed.isEmpty }.map { ($0.name.trimmed, $0.value) }, uniquingKeysWith: { _, last in last })
        if kind == .command {
            return ConnectionsAPI.Draft(name: name, command: command.trimmed, arguments: Self.split(arguments), auth: .none, environment: environment)
        }
        return ConnectionsAPI.Draft(name: name, url: URL(string: address.trimmed), auth: auth, token: auth == .token ? token : nil,
                                    headerName: auth == .header ? headerName.trimmed : nil, headerValue: auth == .header ? headerValue : nil)
    }

    /// The whole command, as it will run. Nil for a server with an address.
    package var commandLine: String? {
        kind == .command ? CommandText.line(command.trimmed, Self.split(arguments)) : nil
    }

    /// What is wrong with the fields now, in the words of the error. Nil when they are complete.
    package var validationError: String? {
        do { try ConnectionsAPI.validate(draft); return nil } catch { return error.localizedDescription }
    }

    /// Which values are secrets: they show as dots and go to the secret store, never to `connections.json` or UserDefaults.
    package var secretFields: [String] {
        var fields: [String] = []
        if kind == .command { fields += environment.filter { !$0.name.trimmed.isEmpty }.map { "environment.\($0.name.trimmed)" } }
        else if auth == .token { fields.append("token") }
        else if auth == .header { fields.append("headerValue") }
        return fields
    }

    /// A browser sign-in cannot be tested before it happens. Signing in is the test, and it runs when the user presses Save.
    package var testsBeforeSaving: Bool { kind == .command || auth != .oauth }

    /// True when Test would first ask the user to agree to run the command.
    package var needsConfirmation: Bool { kind == .command && confirmedCommandLine != commandLine }

    // MARK: Buttons

    package var canTest: Bool { validationError == nil && testsBeforeSaving && outcome != .testing && !saving }

    package var canSave: Bool {
        guard validationError == nil, outcome != .testing, !saving else { return false }
        return testsBeforeSaving ? passed : true
    }

    /// True when the last test found tools for the fields as they stand now.
    private var passed: Bool { testedFields == fingerprint && { if case .tools = outcome { return true } else { return false } }() }

    /// The result to show. A result for fields that have changed since is not shown.
    package var visibleOutcome: Outcome {
        switch outcome {
        case .untested, .testing: return outcome
        default: return testedFields == fingerprint ? outcome : .untested
        }
    }

    package var saveTitle: String { testsBeforeSaving ? "Save" : "Sign in and save" }

    /// The user agreed to run the command line shown.
    package func confirmCommand() { confirmedCommandLine = commandLine }

    /// Runs the test. A command that was not agreed to is not run: `needsConfirmation` is true and the sheet asks first.
    package func test() async {
        guard canTest else { return }
        guard !needsConfirmation else { return }
        outcome = .testing
        let fields = fingerprint
        do {
            let tools = try await connections.test(draft, confirmed: kind == .command)
            outcome = .tools(tools)
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        testedFields = fields
    }

    /// Saves the connection. Returns true when it was saved. A failure stays in `saveError`.
    @discardableResult
    package func save() async -> Bool {
        guard canSave else { return false }
        saving = true
        saveError = nil
        defer { saving = false }
        do {
            if let editing {
                try connections.update(editing, with: draft)
            } else {
                try await connections.addCustom(draft, browser: kind == .remote && auth == .oauth ? browser() : nil)
            }
            return true
        } catch {
            saveError = error.localizedDescription
            return false
        }
    }

    // MARK: Parsing

    private var fingerprint: String {
        let draft = self.draft
        let parts: [String] = [draft.name, draft.url?.absoluteString ?? "", draft.command ?? "", draft.arguments.joined(separator: "\u{1f}"), "\(draft.auth)",
                               draft.token ?? "", draft.headerName ?? "", draft.headerValue ?? "",
                               draft.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1f}")]
        return parts.joined(separator: "\u{1e}")
    }

    /// Splits a line into words. A word in double or single quotes keeps its spaces. A backslash keeps the next character.
    package static func split(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var started = false
        var escaped = false
        for character in line {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\" && quote != "'" { escaped = true; started = true; continue }
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                started = true
            } else if character.isWhitespace {
                if started { words.append(current); current = ""; started = false }
            } else {
                current.append(character)
                started = true
            }
        }
        if started { words.append(current) }
        return words
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
