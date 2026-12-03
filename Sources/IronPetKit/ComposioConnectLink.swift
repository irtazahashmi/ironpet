import Foundation

/// A link Composio gives for connecting an app, found in the result of a tool call.
public struct ComposioConnectLink: Equatable {
    public var app: String?
    public var url: URL

    public init(app: String?, url: URL) { self.app = app; self.url = url }

    /// The text the chat shows for it.
    public var markdown: String {
        "Connect \(app ?? "this app") to continue: [Approve in Composio](\(url.absoluteString)). Composio keeps the connection, and I carry on once you approve."
    }

    /// Connect links in a tool result's text. Only https links on composio.dev count, so a result cannot plant another address.
    public static func find(in text: String) -> [ComposioConnectLink] {
        var links: [ComposioConnectLink] = []
        if let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) {
            collect(object, app: nil, into: &links)
        }
        return links
    }

    private static func collect(_ value: Any, app: String?, into links: inout [ComposioConnectLink]) {
        if let object = value as? [String: Any] {
            let name = (object["toolkit"] ?? object["app"] ?? object["toolkit_slug"] ?? object["name"]) as? String ?? app
            for key in ["redirect_url", "redirectUrl", "connect_url", "auth_url"] {
                if let text = object[key] as? String, let url = URL(string: text), url.scheme == "https",
                   let host = url.host?.lowercased(), host == "composio.dev" || host.hasSuffix(".composio.dev"),
                   !links.contains(where: { $0.url == url }) {
                    links.append(ComposioConnectLink(app: name?.capitalized, url: url))
                }
            }
            for child in object.values { collect(child, app: name, into: &links) }
        } else if let array = value as? [Any] {
            for child in array { collect(child, app: app, into: &links) }
        } else if let text = value as? String, text.hasPrefix("{") || text.hasPrefix("["), let data = text.data(using: .utf8),
                  let nested = try? JSONSerialization.jsonObject(with: data) {
            collect(nested, app: app, into: &links)
        }
    }
}
