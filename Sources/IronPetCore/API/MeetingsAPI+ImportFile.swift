import Foundation

/// The temporary file of `MeetingsAPI.importAudio` with a `body`. Both calls block for as long as the disk takes (up to 1 GiB of bytes),
/// so `importAudio` awaits them through `Task.detached`.
enum MeetingImportFile {
    /// Creates a temporary folder and writes `body` into it as `name`. Returns the folder and the file.
    static func write(_ body: Data, named name: String) throws -> (folder: URL, file: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent((name as NSString).lastPathComponent)
        do { try body.write(to: file) } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return (folder, file)
    }

    static func remove(_ folder: URL) async {
        await Task.detached { try? FileManager.default.removeItem(at: folder) }.value
    }

    static func read(_ url: URL) async throws -> Data {
        try await Task.detached { try Data(contentsOf: url) }.value
    }
}
