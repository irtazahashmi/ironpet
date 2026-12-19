import Foundation

/// The desktop agent's model on the OpenAI Responses API: streamed over server-sent events, each tool call run as soon as its
/// arguments finish. `gpt-6.1-terra` needs the Responses API for tool calls, and one wire format serves every OpenAI model. The
/// request sets `store: false`, so OpenAI keeps no history and no picture; reasoning items come back in the stream and go into the
/// next request's `input` unchanged. Low reasoning effort keeps the GPT-5, GPT-6 and o-series models fast.
package struct OpenAIDesktopProvider: DesktopModelProvider {
    package static let defaultModel = "gpt-6.1-terra"
    package static let endpoint = URL(string: "https://api.openai.com/v1/responses")!

    package let model: String
    private let key: @Sendable () -> String?
    private let transport: DesktopModelTransport
    private let reporter: DesktopUsageReporter?
    private let stall: DesktopStallGuard
    /// The level the task starts at: `reasoning.effort` of every request of the task (part BA).
    private let effort: DesktopEffortLevel

    /// `key` is read for every turn. `reporter` records each request's tokens, also when it is dropped or fails. `effort` is the start level.
    package init(model: String = OpenAIDesktopProvider.defaultModel, key: @escaping @Sendable () -> String?, transport: DesktopModelTransport,
                reporter: DesktopUsageReporter? = nil, stall: DesktopStallGuard = DesktopStallGuard(), effort: DesktopEffortLevel = .low) {
        self.effort = effort
        self.reporter = reporter
        self.stall = stall
        self.model = model
        self.key = key
        self.transport = transport
    }

    package var name: String { "OpenAI \(model)" }

    package var imageLimit: DesktopImageLimit { DesktopImageLimits.openAI }

    package var effortSupport: DesktopEffortSupport {
        DesktopModelOptions.takesReasoning(model) && DesktopModelOptions.takesConfigurationUpdate(openAI: model) ? .perMessage : .none
    }

    package var summaryWriter: DesktopSummaryWriter? {
        OpenAISummaryWriter(key: key, transport: transport, reporter: reporter)
    }

    package func warm() async { await transport.warm(Self.endpoint) }

    /// The request body for a turn. Public to the module so a test can read it. OpenAI caches a prompt prefix of 1,024 tokens or more
    /// by itself, with no markers, so the stored history stays text only and the screen is the last message. Keys are sorted, so
    /// the prefix has the same bytes on every step.
    package func body(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef]) throws -> Data {
        var input = Self.wire(history, effortChanges: effortSupport == .perMessage)
        input.append(Self.screenMessage(screen))
        var body: [String: Any] = [
            "model": model, "stream": true, "store": false, "instructions": system,
            "input": input,
            "tools": tools.map { ["type": "function", "name": $0.name, "description": $0.description, "parameters": $0.schema] as [String: Any] },
            // With `store: false` the reasoning items come back encrypted, to be sent with the next request.
            "include": ["reasoning.encrypted_content"],
        ]
        if let effort = DesktopModelOptions.openAI(model: model, effort: effort).reasoningEffort { body["reasoning"] = ["effort": effort] }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func picture(_ picture: DesktopPicture) -> [String: Any] {
        ["type": "input_image", "image_url": "data:\(picture.mediaType);base64,\(picture.data.base64EncodedString())", "detail": "original"]
    }

    private static func text(_ text: String) -> [String: Any] { ["type": "input_text", "text": text] }

    /// The screen as one user message: its text, each extra picture with its caption, the current picture.
    static func screenMessage(_ screen: DesktopScreenBlock) -> [String: Any] {
        var content: [[String: Any]] = [text(screen.text)]
        for extra in screen.extras {
            if let caption = extra.caption { content.append(text(caption)) }
            content.append(picture(extra))
        }
        for current in screen.sentPictures.dropFirst(screen.extras.count) { content.append(picture(current)) }
        return ["role": "user", "content": content]
    }

    /// The history as Responses input items, text only. A turn's reasoning items come first, as the model returned them, then its
    /// text, then its calls. With `effortChanges`, a result that carries a new effort level is followed by a `configuration_update` item,
    /// before the next user message, with the request-level effort unchanged.
    package static func wire(_ history: [DesktopMessage], effortChanges: Bool = false) -> [[String: Any]] {
        var items: [[String: Any]] = []
        for message in history {
            switch message {
            case .user(let request):
                items.append(["role": "user", "content": [text(request)]])
            case .assistant(let reply, let calls, let opaque):
                for raw in opaque {
                    if let item = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] { items.append(item) }
                }
                if !reply.isEmpty { items.append(["role": "assistant", "content": [["type": "output_text", "text": reply]]]) }
                for call in calls {
                    let arguments = (try? JSONSerialization.data(withJSONObject: call.args, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    items.append(["type": "function_call", "call_id": call.id, "name": call.name, "arguments": arguments])
                }
            case .results(let results, let note):
                for result in results { items.append(["type": "function_call_output", "call_id": result.call.id, "output": result.outcome.text]) }
                if effortChanges, let level = results.last(where: { $0.effort != nil })?.effort {
                    items.append(["type": "configuration_update", "reasoning": ["effort": level]])
                }
                if !note.isEmpty { items.append(["role": "user", "content": [text(note)]]) }
            }
        }
        return items
    }

    package func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                      run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        guard let key = key(), !key.isEmpty else { throw DesktopProviderError("There is no OpenAI key.") }
        let request = DesktopHTTPRequest(url: Self.endpoint,
                                         headers: ["content-type": "application/json", "authorization": "Bearer \(key)"],
                                         body: try body(history: history, screen: screen, system: system, tools: tools))
        let updateSent = effortSupport == .perMessage && history.contains { message in
            if case .results(let results, _) = message { return results.contains { $0.effort != nil } }
            return false
        }
        return try await DesktopStreamTurn(name: "OpenAI", providerID: "openai", model: model, transport: transport, reporter: reporter,
                                           stall: stall.forEffort(DesktopEffort.level(in: history, start: effort)), classifier: .openai,
                                           errorMessage: { OpenAIResponsesStream.errorMessage(in: $0) }, effortUpdateSent: updateSent)
            .run(request, reader: { OpenAIResponsesStream(start: $0) }, run: run)
    }
}

/// Reads the server-sent events of a Responses stream one line at a time. A tool call is complete when its arguments are done, so
/// the call can run while the model still streams the next one.
package struct OpenAIResponsesStream {
    private struct Partial {
        var callID = ""
        var name = ""
        var arguments = ""
        var done = false
    }

    private var partials: [String: Partial] = [:]
    private var order: [String] = []
    package private(set) var text = ""
    package private(set) var stopReason = ""
    package private(set) var usage = DesktopUsage()
    /// Reasoning items of the answer as raw JSON text (sorted keys), to be sent back unchanged with the next request.
    package private(set) var opaque: [String] = []
    /// Seconds from `start` to the first text or argument delta. Nil until one arrives, or when no start was given.
    package private(set) var firstToken: TimeInterval?
    private let start: Date?
    private let clock: () -> Date
    private var sawCall = false

    package init(start: Date? = nil, clock: @escaping () -> Date = { Date() }) {
        self.start = start
        self.clock = clock
    }

    package static func errorMessage(in body: String) -> String? {
        (AnthropicStream.json(body)?["error"] as? [String: Any])?["message"] as? String
    }

    private mutating func touch() {
        if firstToken == nil, let start { firstToken = clock().timeIntervalSince(start) }
    }

    /// `usage.input_tokens` counts the cached tokens; `input_tokens_details.cached_tokens` says how many. OpenAI reports no cache write.
    static func usage(from raw: [String: Any]) -> DesktopUsage {
        let cached = (raw["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
        let input = (raw["input_tokens"] as? Int).map { max($0 - cached, 0) }
        return DesktopUsage(input: input, output: raw["output_tokens"] as? Int, cacheRead: input == nil ? nil : cached)
    }

    /// The calls whose arguments are complete after this line, in order.
    package mutating func feed(_ line: String) throws -> [DesktopToolCall] {
        guard line.hasPrefix("data:") else { return [] }
        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return finish() }
        guard let event = AnthropicStream.json(payload), let type = event["type"] as? String else { return [] }
        switch type {
        case "response.output_item.added":
            guard let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" else { return [] }
            let id = Self.key(event, item)
            var partial = partials[id] ?? Partial()
            partial.callID = item["call_id"] as? String ?? partial.callID
            partial.name = item["name"] as? String ?? partial.name
            if let arguments = item["arguments"] as? String { partial.arguments = arguments }
            partials[id] = partial
            if !order.contains(id) { order.append(id) }
            return []
        case "response.function_call_arguments.delta":
            touch()
            let id = Self.key(event, nil)
            var partial = partials[id] ?? Partial()
            partial.arguments += event["delta"] as? String ?? ""
            partials[id] = partial
            if !order.contains(id) { order.append(id) }
            return []
        case "response.function_call_arguments.done":
            let id = Self.key(event, nil)
            var partial = partials[id] ?? Partial()
            if let arguments = event["arguments"] as? String { partial.arguments = arguments }
            if let name = event["name"] as? String, partial.name.isEmpty { partial.name = name }
            partials[id] = partial
            if !order.contains(id) { order.append(id) }
            return complete(id)
        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any], let kind = item["type"] as? String else { return [] }
            if kind == "reasoning" {
                if let data = try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]) { opaque.append(String(decoding: data, as: UTF8.self)) }
                return []
            }
            guard kind == "function_call" else { return [] }
            let id = Self.key(event, item)
            var partial = partials[id] ?? Partial()
            partial.callID = item["call_id"] as? String ?? partial.callID
            partial.name = item["name"] as? String ?? partial.name
            if !partial.done, let arguments = item["arguments"] as? String { partial.arguments = arguments }
            partials[id] = partial
            if !order.contains(id) { order.append(id) }
            return complete(id)
        case "response.output_text.delta":
            touch()
            text += event["delta"] as? String ?? ""
            return []
        case "response.completed":
            if let response = event["response"] as? [String: Any] {
                if let raw = response["usage"] as? [String: Any] { usage = Self.usage(from: raw) }
            }
            stopReason = sawCall ? "tool_calls" : "stop"
            return finish()
        case "response.incomplete":
            let reason = ((event["response"] as? [String: Any])?["incomplete_details"] as? [String: Any])?["reason"] as? String
            throw DesktopProviderError("OpenAI: the answer stopped early (\(reason ?? "incomplete")).")
        case "response.failed":
            let error = (event["response"] as? [String: Any])?["error"] as? [String: Any]
            throw DesktopProviderError("OpenAI: \(error?["message"] as? String ?? "the request failed")")
        case "error":
            let message = event["message"] as? String ?? (event["error"] as? [String: Any])?["message"] as? String
            throw DesktopProviderError("OpenAI: \(message ?? "stream error")")
        default:
            return []
        }
    }

    /// A call is keyed by its item id, else by its output index.
    private static func key(_ event: [String: Any], _ item: [String: Any]?) -> String {
        if let id = event["item_id"] as? String ?? item?["id"] as? String { return id }
        return "index-\(event["output_index"] as? Int ?? 0)"
    }

    /// Completes every call that is still open. Call it when the stream ends.
    package mutating func finish() -> [DesktopToolCall] {
        var finished: [DesktopToolCall] = []
        for id in order { finished += complete(id) }
        return finished
    }

    private mutating func complete(_ id: String) -> [DesktopToolCall] {
        guard var partial = partials[id], !partial.done, !partial.name.isEmpty else { return [] }
        partial.done = true
        partials[id] = partial
        sawCall = true
        let arguments: [String: Any]? = partial.arguments.isEmpty ? [:] : AnthropicStream.json(partial.arguments)
        var call = DesktopToolCall(id: partial.callID, name: partial.name, args: arguments ?? [:])
        call.malformed = arguments == nil
        return [call]
    }
}

/// Writes the summary of a long task with the cheap model, in one request with no tools and no streaming.
package struct OpenAISummaryWriter: DesktopSummaryWriter {
    package static let model = "gpt-5-mini"
    private let key: @Sendable () -> String?
    private let transport: DesktopModelTransport
    private let reporter: DesktopUsageReporter?

    package init(key: @escaping @Sendable () -> String?, transport: DesktopModelTransport, reporter: DesktopUsageReporter? = nil) {
        self.key = key
        self.transport = transport
        self.reporter = reporter
    }

    package var model: String { Self.model }

    package func body(_ text: String) throws -> Data {
        try body(system: DesktopCompaction.system, text: text, maxTokens: DesktopCompaction.maxTokens)
    }

    package func body(system: String, text: String, maxTokens: Int) throws -> Data {
        let body: [String: Any] = [
            "model": Self.model, "max_output_tokens": maxTokens, "stream": false, "store": false,
            "reasoning": ["effort": "low"], "instructions": system,
            "input": [["role": "user", "content": [["type": "input_text", "text": text]]]],
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    package func summarize(_ text: String) async throws -> DesktopSummary {
        try await complete(system: DesktopCompaction.system, text: text, maxTokens: DesktopCompaction.maxTokens)
    }

    package func complete(system: String, text: String, maxTokens: Int) async throws -> DesktopSummary {
        guard let key = key(), !key.isEmpty else { throw DesktopProviderError("There is no OpenAI key.") }
        let request = DesktopHTTPRequest(url: OpenAIDesktopProvider.endpoint,
                                         headers: ["content-type": "application/json", "authorization": "Bearer \(key)"],
                                         body: try body(system: system, text: text, maxTokens: maxTokens))
        let start = Date()
        let answer = try await transport.stream(request)
        var raw = ""
        for try await line in answer.lines { raw += line; if raw.count > 200_000 { break } }
        guard answer.status == 200 else {
            throw DesktopProviderError("OpenAI HTTP \(answer.status): \(OpenAIResponsesStream.errorMessage(in: raw) ?? String(raw.prefix(300)))")
        }
        guard let json = AnthropicStream.json(raw) else { throw DesktopProviderError("The summary answer was not JSON.") }
        var summary = ""
        for item in json["output"] as? [[String: Any]] ?? [] where item["type"] as? String == "message" {
            for part in item["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "output_text" {
                summary += part["text"] as? String ?? ""
            }
        }
        var usage = DesktopUsage()
        if let raw = json["usage"] as? [String: Any] { usage = OpenAIResponsesStream.usage(from: raw) }
        reporter?.report(provider: "openai", model: Self.model, duration: Date().timeIntervalSince(start), usage: usage)
        return DesktopSummary(text: summary, usage: usage.isEmpty ? nil : usage,
                              cost: reporter?.cost(provider: "openai", model: Self.model, usage: usage))
    }
}
