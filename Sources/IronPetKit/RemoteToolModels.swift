import Foundation

/// One tool a Mac serves to a paired device, as `GET /v1/tools` lists it. The input schema stays JSON text so a caller can hand it to an agent as it is.
public struct RemoteTool: Codable, Equatable, Sendable {
    public var name: String
    public var description: String?
    /// The JSON Schema of the arguments, as JSON text with sorted keys. Nil when the Mac sent none.
    public var inputSchema: String?

    public init(name: String, description: String? = nil, inputSchema: String? = nil) {
        self.name = name; self.description = description; self.inputSchema = inputSchema
    }

    enum CodingKeys: String, CodingKey { case name, description, inputSchema }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        inputSchema = (try c.decodeIfPresent(RawJSON.self, forKey: .inputSchema))?.text
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(description, forKey: .description)
        if let inputSchema, let data = inputSchema.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            try c.encode(RawJSON(object), forKey: .inputSchema)
        }
    }
}

/// Any JSON value, kept as Foundation objects so a schema passes through unchanged.
struct RawJSON: Codable {
    var value: Any
    init(_ value: Any) { self.value = value }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = NSNull() }
        else if let v = try? c.decode(Bool.self) { value = v }
        else if let v = try? c.decode(Int.self) { value = v }
        else if let v = try? c.decode(Double.self) { value = v }
        else if let v = try? c.decode(String.self) { value = v }
        else if let v = try? c.decode([RawJSON].self) { value = v.map(\.value) }
        else { value = try c.decode([String: RawJSON].self).mapValues(\.value) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch value {
        case is NSNull: try c.encodeNil()
        case let v as Bool: try c.encode(v)
        case let v as Int: try c.encode(v)
        case let v as Double: try c.encode(v)
        case let v as String: try c.encode(v)
        case let v as [Any]: try c.encode(v.map(RawJSON.init))
        case let v as [String: Any]: try c.encode(v.mapValues(RawJSON.init))
        default: try c.encodeNil()
        }
    }

    var text: String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// `GET /v1/tools`: the Mac's name and node, and its tools.
public struct RemoteToolList: Codable, Equatable, Sendable {
    public var mac: Mac
    public var tools: [RemoteTool]

    public struct Mac: Codable, Equatable, Sendable {
        public var name: String
        public var nodeID: String?

        enum CodingKeys: String, CodingKey { case name; case nodeID = "node_id" }
    }
}

/// What a tool returned: the text parts joined, and whether the Mac reports an error. A refusal is a result with `isError` set, as for the Mac's own agent.
public struct RemoteToolResult: Codable, Equatable, Sendable {
    public var text: String
    public var isError: Bool

    public init(text: String, isError: Bool) { self.text = text; self.isError = isError }

    struct Content: Codable { var type: String?; var text: String? }
    enum CodingKeys: String, CodingKey { case content, isError }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let parts = try c.decodeIfPresent([Content].self, forKey: .content) ?? []
        text = parts.compactMap(\.text).joined(separator: "\n")
        isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode([Content(type: "text", text: text)], forKey: .content)
        try c.encode(isError, forKey: .isError)
    }
}

/// A call that waits for the asking device to approve it. `label` is "Runs on: <Mac name>".
public struct RemoteToolApprovalRequest: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var tool: String
    public var title: String
    public var detail: String
    public var runsOn: String
    public var label: String

    enum CodingKeys: String, CodingKey { case id, tool, title, detail, label; case runsOn = "runs_on" }
}

/// The answer to a call or to an approval: the call finished, or it waits for a decision.
public enum RemoteToolOutcome: Equatable, Sendable {
    case finished(RemoteToolResult, run: ToolRun?)
    case needsApproval(RemoteToolApprovalRequest)
}

struct RemoteToolReply: Decodable {
    var result: RemoteToolResult?
    var run: ToolRun?
    var approval: RemoteToolApprovalRequest?

    var outcome: RemoteToolOutcome? {
        if let approval { return .needsApproval(approval) }
        if let result { return .finished(result, run: run) }
        return nil
    }
}
