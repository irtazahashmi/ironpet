import Foundation

/// What the host does to a data folder before it opens it for the first time: the backup and the version check. A later change
/// replaces this body. The host calls it once, after it holds `instance.lock` and before `HostApp` opens the database.
package enum HostTakeover {
    package static func prepare(root: URL) throws {}
}
