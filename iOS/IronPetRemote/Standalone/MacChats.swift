import Foundation
import IronPetKit
import Observation

/// A chat with a Mac that is not one of its synced sessions: the Mac's own chat, or one of its agents. The Chats list opens it to start
/// a new chat on the Mac and to go back to the chat the Mac has open.
struct MacChatTarget: Equatable {
    var pairing: PairedDevice
    /// Nil for the Mac's own chat.
    var agentID: String?

    var key: String { SessionChats.key(pairing: pairing, agentID: agentID) }
}

/// One place the Chats list can start a chat: a Mac's chat or agent, or the phone's agent.
struct StandaloneChatChoice: Equatable, Identifiable {
    var option: NewChatPlan.Option
    /// The Mac the choice runs on. Nil for the phone's agent.
    var mac: PairedDevice?
    var id: String { option.id }
}

/// What the standalone phone's Chats list offers on a Mac, and the Mac chat that is open. It does the work of the `phoneChatOpen` switch of the
/// computer tabs for the phone that syncs with its Macs: the chat shown is a session of the phone, a synced session, or this one.
@MainActor @Observable
final class MacChats {
    /// A Mac to start a chat on: its pairing, whether it answered its latest sync, and its agents when it runs more than one.
    struct Mac {
        var pairing: PairedDevice
        var reachable: Bool
        var agents: [NewChatPlan.Agent] = []
    }

    /// The Mac chat on screen, or nil while the phone's own chat or a synced session is.
    private(set) var open: MacChatTarget?
    /// Makes the client for a Mac. Tests pass one that talks to the mock.
    @ObservationIgnored var makeClient: (PairedDevice) -> IronPetClient = { IronPetClient(endpoint: $0.endpoint, token: $0.token) }

    /// The places a new chat can start. Each reachable Mac offers its own chat, or its agents when it runs several, and the phone's agent
    /// follows when it is on. Two Macs list under their own names.
    static func choices(macs: [Mac], phoneAgentOn: Bool, phoneName: String, macChatName: String) -> [StandaloneChatChoice] {
        var choices: [StandaloneChatChoice] = []
        for mac in macs {
            let options = NewChatPlan.options(macReachable: mac.reachable, macName: mac.pairing.displayName, macChatName: macChatName,
                                              macAgents: mac.agents, phoneAgentOn: false, phoneName: phoneName)
            choices += options.map { option in
                var option = option
                option.id = "\(mac.pairing.deviceID)-\(option.id)"
                return StandaloneChatChoice(option: option, mac: mac.pairing)
            }
        }
        if phoneAgentOn {
            let phone = NewChatPlan.options(macReachable: false, macName: "", macChatName: "", macAgents: [], phoneAgentOn: true, phoneName: phoneName)
            choices += phone.map { StandaloneChatChoice(option: $0, mac: nil) }
        }
        return choices
    }

    /// The agents of a Mac that runs several, as `NewChatPlan` takes them. Empty for a Mac with one agent, an old Mac with no list, and
    /// one that does not answer: its own chat is then the only choice on it.
    func agents(of pairing: PairedDevice) async -> [NewChatPlan.Agent] {
        guard let records = try? await makeClient(pairing).agentRecords() else { return [] }
        let enabled = records.filter { $0.enabled && !$0.runsOnPhone }
        return enabled.count > 1 ? enabled.map { NewChatPlan.Agent(id: $0.id, name: $0.displayName) } : []
    }

    /// Shows the chat of `target`, as it is on the Mac now.
    func show(_ target: MacChatTarget) { open = target }

    /// Starts a new chat on the Mac, and shows it. False when the Mac did not take it, and the screen stays as it was.
    @discardableResult
    func startNew(_ target: MacChatTarget) async -> Bool {
        do { try await makeClient(target.pairing).newChat(agentId: target.agentID) } catch { return false }
        open = target
        return true
    }

    /// Leaves the Mac chat, for the phone's own chat or a session of the Chats list.
    func close() { open = nil }
}
