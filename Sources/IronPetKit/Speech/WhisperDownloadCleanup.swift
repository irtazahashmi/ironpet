import Foundation

/// Removes what a speech model download leaves behind. The downloader writes each file as `<name>.incomplete` and renames it when the
/// file is whole, so a download that fails or is cancelled leaves the `.incomplete` files, and a folder that looks like a model.
package enum WhisperDownloadCleanup {
    package static let suffix = ".incomplete"

    /// Deletes every `*.incomplete` file under `root`, at any depth. Returns how many it deleted.
    @discardableResult
    package static func removeIncompleteFiles(in root: URL) -> Int {
        let files = FileManager.default
        guard let walker = files.enumerator(at: root, includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for case let url as URL in walker where url.lastPathComponent.hasSuffix(suffix) {
            if (try? files.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    /// After a download that ended: a model that is whole keeps its files and loses the `.incomplete` ones; a model that is not whole
    /// loses its folder, so no partial model stays and the next download starts clean.
    package static func clean(root: URL, isWhole: Bool) {
        if isWhole {
            removeIncompleteFiles(in: root)
        } else if FileManager.default.fileExists(atPath: root.path) {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
