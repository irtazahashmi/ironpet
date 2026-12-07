import Foundation

/// The API the phone's agent calls.
public enum AgentProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case anthropic, openai
    /// Any server that speaks the Chat Completions format at a base URL the user types, such as a hosted gateway or a model on the home network.
    case compatible

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .anthropic: return "Anthropic (Claude)"
        case .openai: return "OpenAI"
        case .compatible: return "OpenAI-compatible endpoint"
        }
    }

    /// The model a fresh install uses. Anthropic is the default provider, with the current Sonnet.
    public var defaultModel: String {
        switch self {
        case .anthropic: return "claude-sonnet-5-5"
        case .openai: return "gpt-5"
        case .compatible: return ""
        }
    }
}

/// Provider, model and key. The key comes from the Keychain through `AgentKeyProviding`, and is never part of anything written to disk.
public struct AgentConfig: Equatable, Codable, Sendable {
    public var provider: AgentProvider
    public var model: String
    /// The endpoint of a `.compatible` provider, such as `https://example.com/v1`. Ignored by the other providers.
    public var baseURL: URL?

    public init(provider: AgentProvider = .anthropic, model: String? = nil, baseURL: URL? = nil) {
        self.provider = provider
        self.baseURL = baseURL
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.model = trimmed.isEmpty ? provider.defaultModel : trimmed
    }
}

/// Where the loop gets the API key. The app answers from the Keychain, so the loop never sees a store.
public protocol AgentKeyProviding: Sendable {
    func apiKey(for provider: AgentProvider) -> String?
}

/// One tool call the model made. `arguments` is the JSON object the model wrote, as text.
public struct AgentToolCall: Equatable, Sendable {
    public var id: String
    public var name: String
    public var arguments: String

    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    /// The arguments as an object. A call whose arguments do not parse has none, and the tool answers with an error.
    public var object: [String: Any]? {
        let text = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }
}

public struct AgentToolResult: Equatable, Sendable {
    public var callID: String
    public var name: String
    public var text: String
    public var isError: Bool

    public init(callID: String, name: String, text: String, isError: Bool = false) {
        self.callID = callID
        self.name = name
        self.text = text
        self.isError = isError
    }
}

/// A photo on a user turn, already shrunk by the app to fit the providers' limits. `mediaType` is `image/jpeg` or `image/png`.
public struct AgentImage: Equatable, Codable, Sendable {
    public var mediaType: String
    public var data: Data

    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }

    /// The photo as a `data:` URL, which the OpenAI formats take in place of an upload.
    public var dataURL: String { "data:\(mediaType);base64,\(data.base64EncodedString())" }
}

/// One step of the conversation, in the form both providers can be written from.
public enum AgentTurn: Equatable, Sendable {
    case user(String, images: [AgentImage] = [])
    case assistant(text: String, calls: [AgentToolCall])
    case toolResults([AgentToolResult])
}

extension Array where Element == AgentTurn {
    /// The turns with the photos of all but the newest `limit` photos removed, so a long chat of photos stays under a provider's
    /// request size limit. The text of the turn stays.
    public func keepingNewestImages(_ limit: Int) -> [AgentTurn] {
        var remaining = limit
        var out = self
        for index in out.indices.reversed() {
            guard case .user(let text, let images) = out[index], !images.isEmpty else { continue }
            if images.count <= remaining {
                remaining -= images.count
            } else {
                out[index] = .user(text, images: [AgentImage](images.suffix(remaining)))
                remaining = 0
            }
        }
        return out
    }
}

/// What a provider's stream says, after the wire format is read.
public enum AgentStreamEvent: Equatable, Sendable {
    case text(String)
    case toolCall(AgentToolCall)
    case finished
}

/// What the loop reports while it runs, for a screen that shows the reply as it arrives.
public enum AgentLoopEvent: Equatable, Sendable {
    case text(String)
    case toolStarted(name: String)
    case toolFinished(AgentToolResult)
}

public struct AgentError: Error, Equatable, LocalizedError, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
