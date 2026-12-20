import Foundation

/// Which folder directly in the home folder a spoken name means, for "open downloads" and "open my projects folder".
/// Nothing from speech becomes a path: the answer is the name of an existing directory under home, or nil.
package enum DesktopHomeFolders {
    /// The folder that `spoken` means, taken from `list` (the names of the directories directly in `home`), or nil.
    /// A name with a path part, a hidden folder and `Library` never match. Case, spacing and punctuation of the name are ignored.
    package static func resolve(_ spoken: String, home: URL, list: [String]) -> URL? {
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("..") || trimmed.contains("~") || trimmed.hasPrefix(".") { return nil }
        let wanted = key(trimmed)
        guard !wanted.isEmpty else { return nil }
        for name in list.sorted() where !name.hasPrefix(".") && name != "Library" && !name.contains("/") && key(name) == wanted {
            return home.appendingPathComponent(name, isDirectory: true)
        }
        return nil
    }

    /// Lowercase letters and digits only, so "Old Taxes", "old taxes" and "old-taxes" are one name.
    static func key(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
}
