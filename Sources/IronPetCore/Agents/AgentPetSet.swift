import Foundation

/// One pet on screen: the agent it belongs to, its name, its sprite sheet, and its place among the pets.
package struct PetSlot: Equatable, Sendable {
    package var agentID: String
    package var name: String
    /// Path to the sprite sheet. Nil is the bundled Ghost, or the sheet agent 1 uses.
    package var sprite: String?
    /// 0 for the first pet, 1 for the next. Pets of several agents stand side by side, so a second pet does not cover the first.
    package var index: Int

    /// How far left of its default place a pet stands, in points, so pets do not overlap before the user drags them.
    package var offsetX: Double { Double(index) * AgentPetSet.spacing }
}

/// Which pets are on screen: one for each enabled agent, in agent order. The Mac app diffs this against the pets it shows, so enabling an
/// agent adds a pet, disabling one removes it, and a disabled agent's history is not part of it.
package enum AgentPetSet {
    /// Space between two pets at first launch. A pet is 0.6 of a 192-point cell wide, so this leaves a small gap.
    package static let spacing: Double = 120

    package static func slots(for records: [AgentRecord]) -> [PetSlot] {
        records.filter { $0.enabled && $0.runsHere }.sorted { $0.number < $1.number }.enumerated().map { index, record in
            PetSlot(agentID: record.id, name: record.name, sprite: record.pet, index: index)
        }
    }

    /// The pet that shows the active highlight: the active agent's, and only while more than one pet is on screen, so a lone pet looks
    /// as it always did. Nil when the active agent has no pet among `onScreen`, the agent ids of the pets shown.
    package static func highlighted(active: String, onScreen: [String]) -> String? {
        guard onScreen.count > 1, onScreen.contains(active) else { return nil }
        return active
    }

    /// What a click on an agent's pet opens: that agent's chat. Nil for an agent that has no pet on screen.
    package static func chatTarget(clicked agentID: String, in slots: [PetSlot]) -> String? {
        slots.contains { $0.agentID == agentID } ? agentID : nil
    }
}

extension AgentPetSet {
    /// Whether more than one pet is on. Chat headings then name the agent that asks, and the window lists a row for each pet.
    package static func hasSeveral(_ records: [AgentRecord]) -> Bool { slots(for: records).count > 1 }

    /// The agent whose chat the window shows after the pets changed: `current` while its pet is still on, otherwise agent 1,
    /// which cannot be turned off.
    package static func selection(current: String, among agentIDs: [String]) -> String {
        agentIDs.contains(current) ? current : AgentOwner.defaultID
    }
}

/// What a pet's row in the sidebar says about its chat: the working dots, the attention dot, or nothing.
package enum PetRowState: Equatable, Sendable {
    case none, working, attention

    /// `mood` is the pet's chat mood. `selectedAndVisible` is true while that chat is the one on screen, which needs no dot.
    package init(mood: PetMood?, selectedAndVisible: Bool) {
        guard !selectedAndVisible, let mood else {
            self = .none
            return
        }
        switch mood {
        case .working: self = .working
        case .done, .needsInput, .failed: self = .attention
        default: self = .none
        }
    }
}
