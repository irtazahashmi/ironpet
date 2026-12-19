import Foundation

/// The profiles of a Chromium browser (Chrome, Brave, Edge), read from its `Local State` file, and the match of a spoken profile name.
package enum DesktopBrowserProfiles {
    package struct Profile: Equatable {
        /// The profile folder, for `--profile-directory`, such as `Default` or `Profile 1`.
        package var directory: String
        /// The name the user sees, such as "Work".
        package var name: String
    }

    package enum Match: Equatable {
        case profile(Profile)
        case ambiguous([String])
        case unknown([String])
    }

    /// A browser that takes `--profile-directory`: its bundle id and the folder of its `Local State` under Application Support.
    package struct Browser: Equatable {
        package var bundleId: String
        package var supportFolder: String

        package var localStatePath: String { "Library/Application Support/\(supportFolder)/Local State" }
    }

    package static let browsers: [Browser] = [
        Browser(bundleId: "com.google.Chrome", supportFolder: "Google/Chrome"),
        Browser(bundleId: "com.brave.Browser", supportFolder: "BraveSoftware/Brave-Browser"),
        Browser(bundleId: "com.microsoft.edgemac", supportFolder: "Microsoft Edge"),
    ]

    package static func browser(bundleId: String) -> Browser? {
        browsers.first { $0.bundleId == bundleId }
    }

    /// The profiles in `profile.info_cache` of a `Local State` file, sorted by folder name. Empty when the file does not parse.
    package static func parse(localState: Data) -> [Profile] {
        guard let root = (try? JSONSerialization.jsonObject(with: localState)) as? [String: Any],
              let profile = root["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any] else { return [] }
        return cache.compactMap { directory, value -> Profile? in
            guard let info = value as? [String: Any], let name = info["name"] as? String, !name.isEmpty else { return nil }
            return Profile(directory: directory, name: name)
        }.sorted { $0.directory.localizedStandardCompare($1.directory) == .orderedAscending }
    }

    /// The profile a spoken name means. "other" and "my other" pick the one that is not in front when there are exactly two. Names match
    /// without case, by containment in either direction.
    package static func match(_ spoken: String, profiles: [Profile], front: String?) -> Match {
        let names = profiles.map(\.name)
        let said = normalise(spoken)
        guard !said.isEmpty else { return .unknown(names) }
        if said == "other" || said == "another" {
            guard profiles.count >= 2 else { return .unknown(names) }
            let rest = profiles.filter { profile in
                guard let front else { return true }
                return !normalise(front).contains(normalise(profile.name))
            }
            if profiles.count == 2, rest.count == 1 { return .profile(rest[0]) }
            return .ambiguous(rest.isEmpty ? names : rest.map(\.name))
        }
        let hits = profiles.filter { profile in
            let name = normalise(profile.name)
            return name == said || name.contains(said) || said.contains(name)
        }
        if hits.count == 1 { return .profile(hits[0]) }
        // An exact name wins over containment.
        let exact = hits.filter { normalise($0.name) == said }
        if exact.count == 1 { return .profile(exact[0]) }
        if hits.count > 1 { return .ambiguous(hits.map(\.name)) }
        return .unknown(names)
    }

    /// Lowercase words without "profile", "my" and "the", so "my work profile" and "work" are the same name.
    private static func normalise(_ text: String) -> String {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let kept = words.filter { !["profile", "my", "the"].contains($0) }
        return (kept.isEmpty ? words : kept).joined(separator: " ")
    }
}
