import Foundation

/// The apps outside the picked list that are known to be connected: slugs seen connected in a list answer, and slugs an agent passed to
/// `COMPOSIO_MANAGE_CONNECTIONS` in a chat. `COMPOSIO_MANAGE_CONNECTIONS` has no "list all", so this is how an app connected through
/// chat shows up in Settings. The file is `composio-apps.json` in ironpet's data folder. It holds slugs only, at most 100 (the
/// oldest drop first), and is deleted on sign-out.
package final class ComposioKnownApps: @unchecked Sendable {
    package static let limit = 100
    package static let fileName = "composio-apps.json"

    /// With a nil `file` the slugs live in memory only, which is what tests and previews use.
    package init(file: URL? = nil) { self.file = file }

    /// The store in ironpet's data folder.
    package static func standard() -> ComposioKnownApps { ComposioKnownApps(file: Paths.root.appendingPathComponent(fileName)) }

    private let file: URL?
    private let lock = NSLock()
    private var cached: [String]?

    package var slugs: [String] { lock.withLock { load() } }

    /// Adds `slugs`, newest last. A slug that is not a plain lowercase word is ignored, so an agent cannot put anything else in the file.
    package func add(_ new: [String]) {
        lock.withLock {
            var list = load()
            let before = list
            for slug in new.map({ $0.lowercased() }) where Self.isSlug(slug) {
                list.removeAll { $0 == slug }
                list.append(slug)
            }
            if list.count > Self.limit { list.removeFirst(list.count - Self.limit) }
            guard list != before else { return }
            cached = list
            save(list)
        }
    }

    package func clear() {
        lock.withLock {
            cached = []
            if let file { try? FileManager.default.removeItem(at: file) }
        }
    }

    package static func isSlug(_ text: String) -> Bool {
        (1...64).contains(text.count) && text.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// The slugs of the toolkits in the arguments of a `COMPOSIO_MANAGE_CONNECTIONS` call, which are strings or `{name}` objects.
    package static func slugs(inArguments arguments: [String: Any]) -> [String] {
        (arguments["toolkits"] as? [Any] ?? []).compactMap { item in
            let name = (item as? String) ?? (item as? [String: Any])?["name"] as? String
            return name?.lowercased()
        }.filter(isSlug)
    }

    private func load() -> [String] {
        if let cached { return cached }
        var list: [String] = []
        if let file, let data = try? Data(contentsOf: file),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let saved = object["slugs"] as? [String] {
            list = saved.filter(Self.isSlug)
        }
        cached = list
        return list
    }

    private func save(_ list: [String]) {
        guard let file, let data = try? JSONSerialization.data(withJSONObject: ["slugs": list], options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
