import Foundation

/// Where a new chat can run. A computer's agents are offered while it answers, and the phone's agent when it is on. With one option
/// the chat starts there without asking, and with the phone agent off the only options are the computer's (#704).
struct NewChatPlan: Equatable {
    enum Target: Equatable {
        /// The Mac's own chat agent.
        case macDefault
        case macAgent(String)
        case phone

        /// The agent a Mac chat is with, nil for the Mac's own chat and for the phone.
        var agentID: String? {
            if case .macAgent(let id) = self { return id }
            return nil
        }
    }

    struct Option: Equatable, Identifiable {
        var id: String
        var title: String
        var deviceName: String
        var target: Target
    }

    struct Agent: Equatable {
        var id: String
        var name: String
    }

    static func options(macReachable: Bool, macName: String, macChatName: String, macAgents: [Agent], phoneAgentOn: Bool, phoneName: String) -> [Option] {
        var options: [Option] = []
        if macReachable {
            if macAgents.isEmpty {
                options.append(Option(id: "mac", title: macChatName, deviceName: macName, target: .macDefault))
            } else {
                options += macAgents.map { Option(id: "mac-\($0.id)", title: $0.name, deviceName: macName, target: .macAgent($0.id)) }
            }
        }
        if phoneAgentOn { options.append(Option(id: "phone", title: "Phone agent", deviceName: phoneName, target: .phone)) }
        return options
    }

    /// The one place a chat starts without asking, or nil when the user has to pick (or nothing answers).
    static func onlyChoice(_ options: [Option]) -> Option? { options.count == 1 ? options.first : nil }
}
