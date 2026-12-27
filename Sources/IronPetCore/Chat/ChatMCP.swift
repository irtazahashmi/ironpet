import Foundation
import IronPetKit

/// The chat tool agents see (served by `MCPEndpoint` at `POST /mcp`). It only reads, through `ChatAPI`.
@MainActor
package enum ChatMCP {
    package static let names: Set<String> = ["chat_threads_list", widgetShowName, widgetGuideName]

    /// Shows a widget in the chat. Only the user's chat gets it: a background job, a review and an automation's session answer no
    /// one in the chat, so `MCPEndpoint` leaves the tool out of their lists and refuses a call by name.
    package static let widgetShowName = ChatWidgetAgent.showTool
    /// The reference for `chat_widget_show`, from `ChatWidgetCatalogue`. It is hidden and refused for the same callers.
    package static let widgetGuideName = ChatWidgetAgent.guideTool
    /// The tools only the user's own chat sees.
    package static let chatOnly: Set<String> = [widgetShowName, widgetGuideName]

    package static var tools: [[String: Any]] {
        [["name": "chat_threads_list",
          "description": "List an agent's saved chat threads, newest first: id, title, folder, update time and owner. Defaults to the calling agent's threads.",
          "inputSchema": ["type": "object",
                          "properties": ["agentId": ["type": "string", "description": "The agent whose threads to list, such as agent_default for agent 1. Defaults to the calling agent."]],
                          "required": [String]()]],
         ["name": widgetShowName,
          "description": ChatWidgetAgent.showDetail,
          "inputSchema": ["type": "object",
                          "properties": ["script": ["type": "string", "description": "The widget's script, at most 32 KiB."],
                                         "data": ["type": "object", "description": "The JSON object the script reads as ctx.data, at most 32 KiB."],
                                         "text": ["type": "string", "description": "The same content as plain text, for clients that do not draw widgets."],
                                         "title": ["type": "string", "description": "A short title, optional."]],
                          "required": ["script", "text"]]],
         ["name": widgetGuideName,
          "description": ChatWidgetAgent.guideDetail,
          "inputSchema": ["type": "object", "properties": [String: Any](), "required": [String]()]]]
    }

    /// `agent` is the agent the call comes from, used when the arguments name none.
    package static func call(_ name: String, _ arguments: [String: Any], api: ChatAPI, agent: String?) async -> Result<Any, AutomationError> {
        switch name {
        case "chat_threads_list":
            do {
                let threads = try await api.threads(agentId: arguments["agentId"] as? String ?? agent)
                return .success(["threads": threads.map(json)])
            } catch {
                return .failure(.init(message: (error as? APIError)?.message ?? error.localizedDescription))
            }
        case widgetShowName:
            guard let script = arguments["script"] as? String else { return .failure(.init(message: "script is required")) }
            let data = arguments["data"] ?? [String: Any]()
            guard let object = data as? [String: Any] else { return .failure(.init(message: "data must be a JSON object")) }
            switch await api.showWidget(agent: agent, script: script, data: object, text: arguments["text"] as? String ?? "", title: arguments["title"] as? String) {
            case .success(let id): return .success(["shown": true, "id": id.uuidString])
            case .failure(let failure): return .failure(.init(message: failure.message))
            }
        case widgetGuideName:
            return .success(ChatWidgetCatalogue.guide)
        default:
            return .failure(.init(message: "unknown chat tool \(name)"))
        }
    }

    private static func json(_ thread: ChatThreadInfo) -> [String: Any] {
        var object: [String: Any] = ["id": thread.id, "title": thread.title, "workspace": thread.workspace, "agentId": AgentOwner.id(thread.agentId),
                                     "updatedAt": ISO8601DateFormatter().string(from: thread.updatedAt)]
        if let automation = thread.automation { object["automation"] = automation }
        if let ref = thread.ref { object["ref"] = ref }
        return object
    }
}
