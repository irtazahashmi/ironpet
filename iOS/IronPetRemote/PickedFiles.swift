import Foundation
import UniformTypeIdentifiers

/// A file chosen in the chat's Files picker, read for `ChatModel.attach(picked:)`.
struct PickedFile: Sendable {
    let fileName: String
    let contentType: String
    /// The bytes. Nil when the file is over the upload limit and was not read, or could not be read.
    let data: Data?
    /// True when the size from the file's attributes was over the limit. Its bytes are not read.
    let oversize: Bool
}

/// Reads the files of `.fileImporter` off the main thread. The URLs are security scoped: access starts before the size check and
/// ends after the read, inside the same background task.
enum PickedFiles {
    /// Returns one entry per readable file, in the order of `urls`. A file that cannot be read is left out.
    static func load(_ urls: [URL], limit: Int = ChatModel.maxUploadBytes) async -> [PickedFile] {
        await Task.detached { urls.compactMap { read($0, limit: limit) } }.value
    }

    private static func read(_ url: URL, limit: Int) -> PickedFile? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            return PickedFile(fileName: url.lastPathComponent, contentType: type, data: nil, oversize: true)
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return PickedFile(fileName: url.lastPathComponent, contentType: type, data: data, oversize: false)
    }
}
