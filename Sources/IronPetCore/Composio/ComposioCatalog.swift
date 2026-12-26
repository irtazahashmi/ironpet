import Foundation

/// Every app Composio offers, compiled into the program from `Resources/composio/catalog.json` (see `scripts/gen_composio_catalog.py`).
/// Listing and searching apps reads this and never the network, so Composio learns nothing about which apps were looked at. About
/// forty apps are picked: they have a category, a one-line description and an order, and make up the front page.
package struct ComposioCatalog: Sendable {
    /// What connecting an app asks of the user.
    package enum SignIn: String, Codable, Sendable {
        /// Composio has the OAuth app, so the browser sign-in is all it takes.
        case browser
        case none
        /// Dynamic client registration. The sign-in may need extra steps.
        case dcrOAuth = "dcr_oauth"
        /// OAuth without a Composio app. The user brings their own.
        case ownApp = "own_app"
        case apiKey = "api_key"

        /// The mark shown on an app before Connect, or nil when a plain sign-in is all it takes.
        package var mark: String? {
            switch self {
            case .browser, .none: return nil
            case .apiKey: return "Needs an API key"
            case .ownApp: return "Needs your own OAuth app"
            case .dcrOAuth: return "Sign-in may need extra steps"
            }
        }
    }

    /// How an app connects. `direct` is the app's own MCP server at `Entry.url`, with a browser sign-in. `composio` goes through Composio.
    package enum Route: String, Codable, Sendable { case direct, composio }

    package struct Entry: Codable, Equatable, Identifiable, Sendable {
        package var slug: String
        package var name: String
        package var signIn: SignIn
        package var description: String?
        package var category: String?
        package var order: Int?
        /// `composio` unless the catalogue names a direct server.
        package var route: Route = .composio
        /// The MCP endpoint of a direct app.
        package var url: URL?
        package var id: String { slug }
        package var isPicked: Bool { order != nil }

        private enum CodingKeys: String, CodingKey { case slug, name, signIn = "sign_in", description, category, order, route, url }

        package init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            slug = try values.decode(String.self, forKey: .slug)
            name = try values.decode(String.self, forKey: .name)
            signIn = try values.decode(SignIn.self, forKey: .signIn)
            description = try values.decodeIfPresent(String.self, forKey: .description)
            category = try values.decodeIfPresent(String.self, forKey: .category)
            order = try values.decodeIfPresent(Int.self, forKey: .order)
            route = try values.decodeIfPresent(Route.self, forKey: .route) ?? .composio
            url = try values.decodeIfPresent(URL.self, forKey: .url)
        }

        package init(slug: String, name: String, signIn: SignIn, description: String? = nil, category: String? = nil, order: Int? = nil,
                     route: Route = .composio, url: URL? = nil) {
            self.slug = slug; self.name = name; self.signIn = signIn; self.description = description; self.category = category
            self.order = order; self.route = route; self.url = url
        }
    }

    /// The most results a search returns.
    package static let searchLimit = 50

    /// The compiled catalogue, decoded on first use.
    package static let shared = ComposioCatalog(json: Self.json)

    package let entries: [Entry]
    private let bySlug: [String: Entry]
    /// The picked apps, in the order of `picked.json`.
    package let picked: [Entry]
    /// The categories of the picked apps, in order of first appearance.
    package let categories: [String]

    package init(json: String) {
        let decoded = (try? JSONDecoder().decode([Entry].self, from: Data(json.utf8))) ?? []
        entries = decoded
        bySlug = Dictionary(decoded.map { ($0.slug, $0) }, uniquingKeysWith: { first, _ in first })
        picked = decoded.filter(\.isPicked).sorted { ($0.order ?? 0) < ($1.order ?? 0) }
        var seen = Set<String>()
        categories = picked.compactMap(\.category).filter { seen.insert($0).inserted }
    }

    package func entry(_ slug: String) -> Entry? { bySlug[slug.lowercased()] }

    package func picked(in category: String) -> [Entry] { picked.filter { $0.category == category } }

    /// The name to show for `slug`: the catalogue's, or the slug itself for an app it does not list.
    package func name(of slug: String) -> String { entry(slug)?.name ?? slug }

    /// Apps whose name or slug matches `query`, best first, at most `limit`. A name that starts with the query beats one that
    /// contains it, and a picked app beats another app of the same rank.
    package func search(_ query: String, limit: Int = ComposioCatalog.searchLimit) -> [Entry] {
        let needle = Self.normalized(query)
        guard !needle.isEmpty else { return [] }
        var ranked: [(rank: Int, entry: Entry)] = []
        for entry in entries {
            let name = Self.normalized(entry.name), slug = Self.normalized(entry.slug)
            let rank: Int
            if name == needle || slug == needle { rank = 0 }
            else if name.hasPrefix(needle) { rank = 1 }
            else if slug.hasPrefix(needle) { rank = 2 }
            else if name.split(separator: " ").contains(where: { $0.hasPrefix(needle) }) { rank = 3 }
            else if name.contains(needle) { rank = 4 }
            else if slug.contains(needle) { rank = 5 }
            else { continue }
            ranked.append((rank, entry))
        }
        ranked.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.entry.isPicked != $1.entry.isPicked { return $0.entry.isPicked }
            if $0.entry.name.count != $1.entry.name.count { return $0.entry.name.count < $1.entry.name.count }
            return $0.entry.name.localizedCaseInsensitiveCompare($1.entry.name) == .orderedAscending
        }
        return ranked.prefix(limit).map(\.entry)
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: " ")
    }
}
