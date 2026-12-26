import Foundation
import IronPetKit

/// A JSON value a chat widget keeps: its data and its state. Codable, so the item that holds it saves and syncs like any other.
package enum ChatWidgetValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ChatWidgetValue])
    case object([String: ChatWidgetValue])

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([ChatWidgetValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: ChatWidgetValue].self)) }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// The value of a parsed JSON object (`JSONSerialization`), or nil when it holds something that is not JSON.
    package static func from(_ any: Any) -> ChatWidgetValue? {
        guard JSONSerialization.isValidJSONObject([any]),
              let data = try? JSONSerialization.data(withJSONObject: [any]),
              let list = try? JSONDecoder().decode([ChatWidgetValue].self, from: data) else { return nil }
        return list.first
    }

    /// The object as a JSON-compatible dictionary, for the script.
    package static func dictionary(_ object: [String: ChatWidgetValue]) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(object),
              let any = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return any
    }

    /// A dictionary from the JSON object an agent sent, or nil when a value is not JSON.
    package static func object(_ dictionary: [String: Any]) -> [String: ChatWidgetValue]? {
        guard let value = from(dictionary), case .object(let object) = value else { return nil }
        return object
    }

    /// The size of the value as JSON text, in bytes.
    package static func size(_ object: [String: ChatWidgetValue]) -> Int {
        (try? JSONEncoder().encode(object).count) ?? 0
    }
}

/// A widget on an assistant message: the script the agent wrote, the data it gave, the state the person's clicks changed, and the view
/// the script drew from them. The message's own text is the text version every client without widget support shows.
///
/// The saved tree is what a client draws, so showing a thread never runs the script. A click runs it again on the Mac.
package struct ChatWidget: Codable, Equatable, Sendable {
    package init(script: String, data: [String: ChatWidgetValue], state: [String: ChatWidgetValue] = [:], tree: DashboardNode, title: String? = nil, revision: Int = 0) {
        self.script = script
        self.data = data
        self.state = state
        self.tree = tree
        self.title = title
        self.revision = revision
    }

    package var script: String
    /// What the agent gave. A click never changes it.
    package var data: [String: ChatWidgetValue]
    /// What the handlers set through `ironpet.setData`. It is laid over `data` for the script. A null value hides the key of `data`.
    package var state: [String: ChatWidgetValue]
    package var tree: DashboardNode
    package var title: String?
    /// Goes up by one on each click that changed the widget. A click names the revision it saw, so a stale one runs nothing.
    package var revision: Int

    /// `data` with `state` laid over it, as the script's `ironpet.data`.
    package var merged: [String: ChatWidgetValue] { Self.merge(data: data, state: state) }

    package static func merge(data: [String: ChatWidgetValue], state: [String: ChatWidgetValue]) -> [String: ChatWidgetValue] {
        var merged = data
        for (key, value) in state {
            if value == .null { merged[key] = nil } else { merged[key] = value }
        }
        return merged
    }
}

/// Holds a widget on an item and decodes it leniently: a value this build cannot read is no widget, so the item stays and shows its
/// text version. A thread file or a synced chunk never fails because of it.
@propertyWrapper
package struct LenientChatWidget: Codable, Equatable, Sendable {
    package var wrappedValue: ChatWidget?

    package init(wrappedValue: ChatWidget?) { self.wrappedValue = wrappedValue }

    package init(from decoder: Decoder) throws {
        wrappedValue = try? decoder.singleValueContainer().decode(ChatWidget.self)
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    /// A missing or unreadable `widget` key is no widget.
    package func decode(_ type: LenientChatWidget.Type, forKey key: Key) throws -> LenientChatWidget {
        (try? decodeIfPresent(LenientChatWidget.self, forKey: key)) ?? LenientChatWidget(wrappedValue: nil)
    }
}

extension KeyedEncodingContainer {
    /// An item without a widget saves no `widget` key, so its file is the one an older build reads.
    package mutating func encode(_ value: LenientChatWidget, forKey key: Key) throws {
        guard value.wrappedValue != nil else { return }
        try encodeIfPresent(value.wrappedValue, forKey: key)
    }
}
