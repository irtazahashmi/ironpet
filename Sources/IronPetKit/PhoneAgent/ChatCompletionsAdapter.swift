import Foundation

/// The Chat Completions format with streaming: `POST <base URL>/chat/completions` with `stream: true`. Servers that copy OpenAI's older API
/// speak it, so the user picks the base URL and the key.
public struct ChatCompletionsAdapter: AgentProviderAdapter {
    public init() {}

    /// `<base URL>/chat/completions`, with one slash between them. Nil for a base URL that is not http or https.
    public static func endpoint(baseURL: URL?) -> URL? {
        guard let baseURL, let host = baseURL.host?.lowercased(), !host.isEmpty else { return nil }
        let scheme = baseURL.scheme?.lowercased()
        // The key goes in a header, so plain http is only for an endpoint on the phone's own network.
        guard scheme == "https" || (scheme == "http" && isLocalHost(host)) else { return nil }
        var text = baseURL.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text + "/chat/completions")
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 10 || parts[0] == 127 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))
    }

    public func request(system: String, turns: [AgentTurn], tools: [any AgentTool], config: AgentConfig, apiKey: String) throws -> AgentHTTPRequest {
        guard let url = Self.endpoint(baseURL: config.baseURL) else { throw AgentError("Enter the base URL of the endpoint, such as https://example.com/v1.") }
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for turn in turns {
            switch turn {
            case .user(let text, let images):
                if images.isEmpty {
                    messages.append(["role": "user", "content": text])
                } else {
                    let parts: [[String: Any]] = [["type": "text", "text": text]] + images.map { ["type": "image_url", "image_url": ["url": $0.dataURL]] }
                    messages.append(["role": "user", "content": parts])
                }
            case .assistant(let text, let calls):
                var message: [String: Any] = ["role": "assistant", "content": text]
                if !calls.isEmpty {
                    message["tool_calls"] = calls.map { ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments.isEmpty ? "{}" : $0.arguments]] }
                }
                messages.append(message)
            case .toolResults(let results):
                for result in results { messages.append(["role": "tool", "tool_call_id": result.callID, "content": result.text]) }
            }
        }
        var body: [String: Any] = ["model": config.model, "messages": messages, "stream": true]
        if !tools.isEmpty {
            body["tools"] = tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.detail, "parameters": AgentJSON.object($0.schema).any]] }
        }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return AgentHTTPRequest(url: url, headers: ["authorization": "Bearer \(apiKey)", "content-type": "application/json", "accept": "text/event-stream"], body: data)
    }

    public func makeReader() -> any AgentStreamReading { Reader() }

    private final class Reader: AgentStreamReading {
        /// Calls arrive in pieces keyed by index: the id and name first, then the arguments.
        private var calls: [Int: (id: String, name: String, json: String)] = [:]

        func read(_ event: SSEEvent) throws -> [AgentStreamEvent] {
            if event.data == "[DONE]" { return flush() + [.finished] }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] else { return [] }
            if let error = object["error"] as? [String: Any] { throw AgentError((error["message"] as? String) ?? "The endpoint returned an error") }
            guard let choice = (object["choices"] as? [[String: Any]])?.first else { return [] }
            var out: [AgentStreamEvent] = []
            if let delta = choice["delta"] as? [String: Any] {
                if let text = delta["content"] as? String, !text.isEmpty { out.append(.text(text)) }
                for piece in delta["tool_calls"] as? [[String: Any]] ?? [] {
                    let index = piece["index"] as? Int ?? 0
                    var call = calls[index] ?? ("", "", "")
                    if let id = piece["id"] as? String { call.id = id }
                    if let function = piece["function"] as? [String: Any] {
                        if let name = function["name"] as? String { call.name += name }
                        if let arguments = function["arguments"] as? String { call.json += arguments }
                    }
                    calls[index] = call
                }
            }
            switch choice["finish_reason"] as? String {
            case "length": throw AgentError("The answer was cut off because it reached the length limit.")
            case .some: out += flush()
            case .none: break
            }
            return out
        }

        private func flush() -> [AgentStreamEvent] {
            let ready = calls.keys.sorted().compactMap { calls[$0] }.map { AgentStreamEvent.toolCall(AgentToolCall(id: $0.id, name: $0.name, arguments: $0.json)) }
            calls = [:]
            return ready
        }
    }
}
