import Foundation
import Observation

/// Whether the phone agent asks before a Composio action that sends, posts, deletes or pays.
enum PhoneApprovalMode: String, CaseIterable, Identifiable {
    case ask
    case dontAsk

    var id: String { rawValue }
    var title: String { self == .ask ? "Ask before sending" : "Don't ask" }
}

/// One tool the user chose to allow without a card. `name` is the exact Composio action slug or Mac tool name.
struct PhoneAllowedTool: Hashable, Identifiable {
    enum Kind: String { case composio, mac }
    let kind: Kind
    let name: String

    var id: String { key }
    /// What `UserDefaults` stores. The kind keeps a Mac tool from matching an action slug of the same name.
    var key: String { "\(kind.rawValue):\(name)" }

    init(kind: Kind, name: String) { self.kind = kind; self.name = name }

    init?(key: String) {
        guard let colon = key.firstIndex(of: ":"), let kind = Kind(rawValue: String(key[..<colon])) else { return nil }
        self.init(kind: kind, name: String(key[key.index(after: colon)...]))
    }
}

/// The phone's approval mode and its Always-allow list. They stay on this phone, in `UserDefaults`, and no other device reads them.
@MainActor @Observable
final class PhoneApprovalPolicy {
    static let modeKey = "phoneAgent.approvalMode"
    static let allowedKey = "phoneAgent.alwaysAllowed"

    var mode: PhoneApprovalMode { didSet { defaults.set(mode.rawValue, forKey: Self.modeKey) } }
    private(set) var allowed: [PhoneAllowedTool]

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = defaults.string(forKey: Self.modeKey).flatMap(PhoneApprovalMode.init(rawValue:)) ?? .ask
        allowed = (defaults.stringArray(forKey: Self.allowedKey) ?? []).compactMap(PhoneAllowedTool.init(key:))
    }

    func isAllowed(_ tool: PhoneAllowedTool) -> Bool { allowed.contains(tool) }

    /// Remembers each tool, exactly as named. A name already in the list is not added twice.
    func allow(_ tools: [PhoneAllowedTool]) {
        for tool in tools where !allowed.contains(tool) { allowed.append(tool) }
        save()
    }

    func remove(_ tool: PhoneAllowedTool) {
        allowed.removeAll { $0 == tool }
        save()
    }

    /// Whether a call runs with no card. A Composio call needs every one of its slugs allowed, or the mode "Don't ask". A Mac tool
    /// needs its own entry in both modes.
    func runsWithoutCard(composio slugs: [String]) -> Bool {
        mode == .dontAsk || (!slugs.isEmpty && slugs.allSatisfy { isAllowed(PhoneAllowedTool(kind: .composio, name: $0)) })
    }

    func runsWithoutCard(macTool name: String) -> Bool { isAllowed(PhoneAllowedTool(kind: .mac, name: name)) }

    private func save() { defaults.set(allowed.map(\.key), forKey: Self.allowedKey) }
}
