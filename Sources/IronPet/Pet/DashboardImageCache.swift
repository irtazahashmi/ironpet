import AppKit

/// Decoded pictures of `Image({ path })` nodes, keyed by file path and modification date. A redraw of the dashboard asks again for
/// every picture, and a hit skips the read and the decode. A file that changed on disk has a new date, so it misses and loads again.
final class DashboardImageCache {
    private struct Key: Hashable {
        let path: String
        let modified: Date
    }

    private final class Entry {
        let key: Key
        let image: NSImage
        init(key: Key, image: NSImage) { self.key = key; self.image = image }
    }

    private let cache = NSCache<NSString, Entry>()
    /// How many times a file was read. A test reads it to see that a hit does not read again.
    private(set) var loads = 0

    init(limit: Int = 64) { cache.countLimit = limit }

    /// The picture in `file`, from the cache when its path and modification date match a load.
    func image(at file: URL) -> NSImage? {
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date ?? .distantPast
        let key = Key(path: file.path, modified: modified)
        let name = file.path as NSString
        if let hit = cache.object(forKey: name), hit.key == key { return hit.image }
        guard let image = NSImage(contentsOf: file) else {
            cache.removeObject(forKey: name)
            return nil
        }
        loads += 1
        cache.setObject(Entry(key: key, image: image), forKey: name)
        return image
    }
}
