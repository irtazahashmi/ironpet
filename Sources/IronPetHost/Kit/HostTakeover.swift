import Foundation
import IronPetCore
import IronPetKit

/// What the server does before it first opens a data folder that the Swift app wrote: refuse data from a newer ironpet, make a
/// complete and verified backup next to the folder, and record that it did. Nothing in the folder changes until the backup is whole.
/// The caller holds `instance.lock` first, so the Swift app cannot write during the backup.
package enum HostTakeover {
    /// Exit status when the backup fails. The folder is untouched.
    package static let backupFailedStatus: Int32 = 4
    /// Exit status when the data was written by a newer ironpet.
    package static let newerDataStatus: Int32 = 5
    package static let markerName = "server-opened.json"

    package struct Failure: Error, LocalizedError, Equatable {
        package let status: Int32
        package let message: String
        package var errorDescription: String? { message }
    }

    /// The parts a test replaces.
    package struct Environment {
        /// Copies one file that is not a database. Fails when the file cannot be read or the target cannot be written.
        package var copier: (URL, URL) throws -> Void
        /// Free bytes on the volume that holds `url`.
        package var freeSpace: (URL) -> Int64
        package var now: () -> Date
        /// Whether a copied database passes `PRAGMA integrity_check`.
        package var integrity: (URL) throws -> Bool
        /// The newest schema this build knows.
        package var knownSchema: Int
        /// The server's version, for the marker.
        package var version: String
        /// Called with the bytes copied and the total, at most once a second and once at the end.
        package var progress: (Int64, Int64) -> Void

        package static var live: Environment {
            Environment(
                copier: { try FileManager.default.copyItem(at: $0, to: $1) },
                freeSpace: { url in
                    ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
                },
                now: Date.init,
                integrity: { try DatabaseFile.passesIntegrityCheck(at: $0) },
                knownSchema: AppMigrations.latestVersion,
                version: HostApp.releaseVersion(bundle: .main, executableFolder: Bundle.main.executableURL?.deletingLastPathComponent()),
                progress: { done, total in
                    print("backup progress \(done) \(total)")
                    fflush(stdout)
                })
        }
    }

    /// Names that belong to a running instance, not to the data: they are not copied.
    private static let rootExclusions: Set<String> = ["instance.lock", "port", "token"]

    /// Checks the data and, when the server has not opened the folder before, backs it up and writes the marker.
    /// Returns the backup folder, or nil when none was made (marker present, or no `ironpet.db`).
    /// Throws `Failure` with the exit status to use.
    @discardableResult
    package static func prepare(root: URL, environment: Environment = .live) throws -> URL? {
        let root = root.standardizedFileURL
        let database = root.appendingPathComponent("ironpet.db")
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: database.path) else { return nil }
        // Read the version first, so newer data stops here before any copy.
        let schema: Int
        do { schema = try DatabaseFile.schemaVersion(at: database) } catch {
            throw Failure(status: backupFailedStatus, message: "cannot read \(database.path): \(error.localizedDescription)")
        }
        if schema > environment.knownSchema {
            throw Failure(status: newerDataStatus,
                          message: "this data was written by a newer ironpet (schema \(schema), this server knows \(environment.knownSchema))")
        }
        if fileManager.fileExists(atPath: root.appendingPathComponent(markerName).path) { return nil }
        let backup = try makeBackup(of: root, environment: environment)
        do {
            try writeMarker(root: root, schema: environment.knownSchema, backup: backup, environment: environment)
        } catch {
            try? fileManager.removeItem(at: backup)
            throw Failure(status: backupFailedStatus, message: "cannot write \(markerName): \(error.localizedDescription)")
        }
        return backup
    }

    /// Writes the marker when the folder has none. The server calls it once its own data exists, which covers a fresh folder.
    package static func markOpened(root: URL, environment: Environment = .live) {
        let root = root.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: root.appendingPathComponent(markerName).path) else { return }
        try? writeMarker(root: root, schema: environment.knownSchema, backup: nil, environment: environment)
    }

    private static func writeMarker(root: URL, schema: Int, backup: URL?, environment: Environment) throws {
        var object: [String: Any] = [
            "version": environment.version, "schema": schema,
            "date": ISO8601DateFormatter().string(from: environment.now()),
        ]
        object["backup"] = backup?.path ?? NSNull()
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let file = root.appendingPathComponent(markerName)
        try data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    // MARK: Backup

    private struct Entry {
        let relative: String
        let source: URL
        let isDirectory: Bool
        let isDatabase: Bool
        let size: Int64
        let permissions: Int
    }

    private static func makeBackup(of root: URL, environment: Environment) throws -> URL {
        let fileManager = FileManager.default
        let parent = root.deletingLastPathComponent()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        var name = "\(root.lastPathComponent)-backup-\(formatter.string(from: environment.now()))"
        var number = 2
        while fileManager.fileExists(atPath: parent.appendingPathComponent(name).path) {
            name = "\(root.lastPathComponent)-backup-\(formatter.string(from: environment.now()))-\(number)"
            number += 1
        }
        let final = parent.appendingPathComponent(name)
        let partial = parent.appendingPathComponent(name + ".partial")
        func fail(_ reason: String) -> Failure {
            try? fileManager.removeItem(at: partial)
            return Failure(status: backupFailedStatus, message: "backup failed, nothing was changed: \(reason)")
        }
        let entries: [Entry]
        do { entries = try list(root) } catch { throw fail("cannot read \(root.path): \(error.localizedDescription)") }
        let total = entries.reduce(Int64(0)) { $0 + $1.size }
        // The copies of the databases can be a little smaller than the files, never larger by more than the WAL, which `size` counts.
        let needed = total + total / 10
        let free = environment.freeSpace(parent)
        guard free >= needed else {
            throw fail("not enough free space (\(free) bytes free, \(needed) needed)")
        }
        do {
            try? fileManager.removeItem(at: partial)
            try fileManager.createDirectory(at: partial, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var done: Int64 = 0
            var lastReport = Date.distantPast
            for entry in entries {
                let target = partial.appendingPathComponent(entry.relative)
                if entry.isDirectory {
                    try fileManager.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: entry.permissions])
                    continue
                }
                try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if entry.isDatabase {
                    try DatabaseFile.backup(from: entry.source, to: target)
                    try fileManager.setAttributes([.posixPermissions: entry.permissions], ofItemAtPath: target.path)
                } else {
                    try environment.copier(entry.source, target)
                }
                done += entry.size
                let now = environment.now()
                if now.timeIntervalSince(lastReport) >= 1 {
                    lastReport = now
                    environment.progress(done, total)
                }
            }
            environment.progress(total, total)
            try verify(entries: entries, in: partial, environment: environment)
            try fileManager.moveItem(at: partial, to: final)
        } catch let failure as Failure {
            throw fail(failure.message)
        } catch {
            throw fail(error.localizedDescription)
        }
        return final
    }

    /// Every file and symlink of the folder except the instance's own, in an order that creates a folder before what is in it.
    private static func list(_ root: URL) throws -> [Entry] {
        let fileManager = FileManager.default
        var entries: [Entry] = []
        guard let walker = fileManager.enumerator(atPath: root.path) else { throw Failure(status: backupFailedStatus, message: "cannot list \(root.path)") }
        for case let relative as String in walker {
            let url = root.appendingPathComponent(relative)
            if rootExclusions.contains(relative) || url.pathExtension == "sock" { continue }
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            let type = attributes[.type] as? FileAttributeType
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
            if type == .typeDirectory {
                entries.append(Entry(relative: relative, source: url, isDirectory: true, isDatabase: false, size: 0, permissions: permissions))
            } else if type == .typeSocket {
                continue
            } else {
                let isDatabase = type == .typeRegular && DatabaseFile.isSQLite(url)
                entries.append(Entry(relative: relative, source: url, isDirectory: false, isDatabase: isDatabase,
                                     size: (attributes[.size] as? NSNumber)?.int64Value ?? 0, permissions: permissions))
            }
        }
        // A database's journal files are not copied: the backup API folds them into the copy.
        let databases = Set(entries.filter(\.isDatabase).map(\.relative))
        return entries.filter { entry in
            !["-wal", "-shm", "-journal"].contains { suffix in entry.relative.hasSuffix(suffix) && databases.contains(String(entry.relative.dropLast(suffix.count))) }
        }
    }

    /// File count and bytes of the copy equal the source's, and every database copy passes the integrity check with the source's row counts.
    private static func verify(entries: [Entry], in partial: URL, environment: Environment) throws {
        var bytes: Int64 = 0, expected: Int64 = 0
        var count = 0
        for entry in entries where !entry.isDirectory {
            let target = partial.appendingPathComponent(entry.relative)
            guard FileManager.default.fileExists(atPath: target.path) || (try? FileManager.default.destinationOfSymbolicLink(atPath: target.path)) != nil else {
                throw Failure(status: backupFailedStatus, message: "\(entry.relative) is missing from the copy")
            }
            count += 1
            if entry.isDatabase {
                guard try environment.integrity(target) else { throw Failure(status: backupFailedStatus, message: "the copy of \(entry.relative) fails the integrity check") }
                guard try DatabaseFile.rowCounts(at: target) == DatabaseFile.rowCounts(at: entry.source) else {
                    throw Failure(status: backupFailedStatus, message: "the copy of \(entry.relative) has other row counts than the original")
                }
            } else {
                let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
                expected += entry.size
                bytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0
            }
        }
        let files = entries.filter { !$0.isDirectory }.count
        guard count == files, bytes == expected else {
            throw Failure(status: backupFailedStatus, message: "the copy has \(count) files and \(bytes) bytes, the folder has \(files) and \(expected)")
        }
    }
}
