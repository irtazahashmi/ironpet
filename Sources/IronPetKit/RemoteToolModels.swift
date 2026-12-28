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

/// One picture a device returned as an MCP image block: base64 data and its type. Only blocks that pass `RemoteToolResult.check` become one.
public struct RemoteToolImage: Equatable, Sendable {
    public var data: String
    public var mimeType: String

    public init(data: String, mimeType: String) { self.data = data; self.mimeType = mimeType }
}

/// What a tool returned: the text parts joined, the pictures that passed the checks, and whether the Mac reports an error. A refusal is a result with `isError` set, as for the Mac's own agent.
public struct RemoteToolResult: Codable, Equatable, Sendable {
    public var text: String
    public var isError: Bool
    /// Image blocks of a desktop app's tool, in order. A phone or another Mac sends none. A block that failed a check is not here, and `text` says it was left out.
    public var images: [RemoteToolImage]

    public init(text: String, isError: Bool, images: [RemoteToolImage] = []) { self.text = text; self.isError = isError; self.images = images }

    /// The types an image block may have, and the most bytes its data may decode to.
    public static let imageTypes: Set<String> = ["image/jpeg", "image/png"]
    public static let maxImageBytes = 1 << 20

    struct Content: Codable {
        var type: String?; var text: String?; var data: String?; var mimeType: String?

        init(type: String? = nil, text: String? = nil, data: String? = nil, mimeType: String? = nil) {
            self.type = type; self.text = text; self.data = data; self.mimeType = mimeType
        }

        /// A field of the wrong JSON type reads as missing, so one malformed block cannot fail the whole result.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            type = try? c.decodeIfPresent(String.self, forKey: .type)
            text = try? c.decodeIfPresent(String.self, forKey: .text)
            data = try? c.decodeIfPresent(String.self, forKey: .data)
            mimeType = try? c.decodeIfPresent(String.self, forKey: .mimeType)
        }

        enum Keys: String, CodingKey { case type, text, data, mimeType }
    }
    /// The most pictures one result passes on. More are left out with a text line.
    public static let maxImages = 4
    enum CodingKeys: String, CodingKey { case content, isError }

    /// Why an image block cannot go to the agent, or nil when it can.
    static func check(_ part: Content) -> String? {
        guard let mime = part.mimeType, imageTypes.contains(mime) else { return "its type is not image/jpeg or image/png" }
        guard let data = part.data, !data.isEmpty else { return "it has no data" }
        // Base64 grows 3 bytes to 4, so a longer string cannot decode to 1 MiB or less. This stops a huge string before it is decoded.
        guard data.utf8.count <= (maxImageBytes + 2) / 3 * 4 else { return "it is larger than 1 MiB" }
        guard let decoded = Data(base64Encoded: data) else { return "its data is not valid base64" }
        return decoded.count > maxImageBytes ? "it is larger than 1 MiB" : nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let parts = try c.decodeIfPresent([Content].self, forKey: .content) ?? []
        var lines: [String] = []
        var found: [RemoteToolImage] = []
        for part in parts {
            if part.type == "image" {
                if found.count >= Self.maxImages {
                    lines.append("[an image was left out: a result carries at most \(Self.maxImages) images]")
                } else if let reason = Self.check(part) {
                    lines.append("[an image was left out: \(reason)]")
                } else if let data = part.data, let mime = part.mimeType {
                    found.append(RemoteToolImage(data: data, mimeType: mime))
                }
            } else if let text = part.text {
                lines.append(text)
            }
        }
        text = lines.joined(separator: "\n")
        images = found
        isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
    }

    /// The Mac-to-Mac route and the phone carry text only: the encoded form has no images.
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
