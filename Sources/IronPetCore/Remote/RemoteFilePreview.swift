import Foundation
import IronPetKit

/// A file the phone asked to preview: a text file's first bytes, an image, a PDF or one part of a video.
package struct FilePreview: Equatable {
    package var data: Data
    package var contentType: String
    package var name: String
    /// True when a text file was longer than `RemoteFilePreview.maxTextBytes` and `data` holds only its start.
    package var truncated: Bool
    /// Set for a video: `data` holds only these bytes of the file, and the route answers 206.
    package var byteRange: ByteRange? = nil
}

/// One entry of a folder the phone asked to list.
package struct FolderEntry: Equatable {
    package var name: String
    package var isFolder: Bool
    /// The size in bytes of a file, nil for a folder.
    package var size: Int?
    package var modified: Date?
}

/// The entries of one folder, not those of its subfolders.
package struct FolderListing: Equatable {
    /// The folder with `~`, `..` and symbolic links resolved.
    package var path: String
    package var entries: [FolderEntry]
}

/// What the phone may read through `GET /v1/files/preview`. A path is allowed inside the folders the open chat works in, or when a message of the thread the phone names mentions that exact file.
/// The check runs on the path after `~`, `..` and symbolic links are resolved, so a link inside a folder cannot reach outside it. A mentioned folder opens nothing below it.
/// Key and `.env` files are refused even when mentioned, because they hold secrets and no preview needs them.
package enum RemoteFilePreview {
    /// The most bytes of a text file the route sends. A phone shows a file, it does not edit one.
    package static let maxTextBytes = 256 * 1024
    /// The most bytes of one image, the same limit as an attachment.
    package static let maxImageBytes = RemoteUploads.maxBytes

    /// The most bytes of one PDF, the same limit as an image.
    package static let maxPDFBytes = RemoteUploads.maxBytes

    /// The error code of a preview request for a folder.
    package static let folderCode = "is_folder"

    private static let secretExtensions: Set<String> = ["pem", "key", "p12", "pfx", "keychain", "keychain-db"]
    private static let secretFolders: Set<String> = [".ssh", ".aws", ".gnupg", ".kube", ".docker", ".ironpet", "keychains"]
    private static let secretNames: Set<String> = [".netrc", ".npmrc", ".pypirc", ".git-credentials", "credentials", "credentials.json"]
    private static let secretPrefixes = ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"]

    /// The absolute paths the text messages of a thread mention, found with the detection the chat uses to make paths tappable. `~/` is expanded to `home`.
    package static func mentionedPaths(in items: [ChatItem], home: String = NSHomeDirectory()) -> [String] {
        var paths: [String] = []
        for item in items {
            switch item.kind {
            case .user(let text), .assistant(let text): paths += ChatFilePaths.detect(in: text, home: home).map(\.path)
            default: break
            }
        }
        return paths
    }

    /// A path that starts at the root: `/` on the Mac and Linux, and a drive letter or `\\` on Windows.
    private static func isAbsolute(_ path: String) -> Bool {
        #if os(Windows)
        let letters = Array(path.utf8.prefix(3))
        if letters.count == 3, letters[1] == UInt8(ascii: ":"), letters[2] == UInt8(ascii: "/") || letters[2] == UInt8(ascii: "\\"),
           (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(letters[0] & 0xDF) { return true }
        return path.hasPrefix("\\\\") || path.hasPrefix("/")
        #else
        return path.hasPrefix("/")
        #endif
    }

    private static func canonical(_ path: String) -> URL {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    /// The file `raw` names, if it is inside one of `roots` or equal to one of `mentioned`. Nothing about other files is revealed: a missing file and an
    /// existing one are both refused alike.
    package static func resolve(_ raw: String, roots: [String], mentioned: [String] = [], home: String = NSHomeDirectory()) throws -> URL {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("~/") { path = home + path.dropFirst() }
        guard isAbsolute(path), !path.contains("\0") else { throw RemoteFailure.invalid("a file path must be absolute") }
        let file = canonical(path)
        let inside = roots.contains { root in
            let base = canonical(root).path
            return base != "/" && !base.hasSuffix(":/") && (file.path == base || file.path.hasPrefix(base + "/"))
        }
        guard inside || mentioned.contains(where: { canonical($0).path == file.path }) else {
            throw RemoteFailure(status: 403, code: "forbidden", message: "the Mac only previews files inside the folders its chat works in, or files the chat mentioned")
        }
        if isSecret(file) {
            throw RemoteFailure(status: 403, code: "forbidden", message: "the Mac does not send keys or .env files to the phone")
        }
        return file
    }

    /// True for a key, a `.env` file or anything inside a folder that holds secrets.
    private static func isSecret(_ file: URL) -> Bool {
        // The Mac's volume ignores case, so `.ENV` and `ID_RSA` name the same files as `.env` and `id_rsa`.
        let parts = file.pathComponents.map { $0.lowercased() }
        let name = file.lastPathComponent.lowercased()
        return name.hasPrefix(".env") || secretExtensions.contains(file.pathExtension.lowercased()) || secretNames.contains(name)
            || parts.contains(where: secretFolders.contains) || secretPrefixes.contains(where: name.hasPrefix)
    }

    /// The entries of the folder `folder`, which `resolve` has already allowed: folders first, then files, each group by name. Hidden entries, keys and
    /// `.env` files are left out, so the list shows nothing that opening it would refuse for that reason. It does not look below the folder.
    package static func list(_ folder: URL) throws -> FolderListing {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "there is no such folder on the Mac")
        }
        guard isDirectory.boolValue else { throw RemoteFailure.invalid("this is a file, not a folder") }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "the Mac cannot read this folder")
        }
        var entries: [FolderEntry] = []
        for url in urls where !isSecret(url) {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isFolder = values?.isDirectory == true
            entries.append(FolderEntry(name: url.lastPathComponent, isFolder: isFolder, size: isFolder ? nil : values?.fileSize, modified: values?.contentModificationDate))
        }
        entries.sort { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return FolderListing(path: folder.path, entries: entries)
    }

    /// Reads the preview of `file`: an image up to `maxImageBytes`, the start of a text file, or for a video the part `rangeHeader` asks for.
    package static func read(_ file: URL, rangeHeader: String? = nil) throws -> FilePreview {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "there is no such file on the Mac")
        }
        // The code lets a newer phone open the folder listing instead. An older one shows the message.
        guard !isDirectory.boolValue else { throw RemoteFailure(status: 400, code: Self.folderCode, message: "this is a folder, not a file") }
        // A pipe or device inside the folder would block the read, so only regular files are opened.
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { throw unsupported }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? nil
        guard let size else { throw RemoteFailure(status: 404, code: "not_found", message: "the Mac cannot read this file") }

        if let type = RemoteVideoPreview.contentType(for: file) {
            let part = try RemoteVideoPreview.read(file, size: size, rangeHeader: rangeHeader)
            return FilePreview(data: part.data, contentType: type, name: file.lastPathComponent, truncated: false, byteRange: part.range)
        }

        if file.pathExtension.lowercased() == "pdf" {
            guard size <= maxPDFBytes else { throw RemoteFailure(status: 413, code: "too_large", message: "the PDF is too large to send to the phone") }
            guard let data = try? Data(contentsOf: file) else { throw RemoteFailure(status: 404, code: "not_found", message: "the Mac cannot read this file") }
            guard data.starts(with: Data("%PDF".utf8)) else { throw unsupported }
            return FilePreview(data: data, contentType: "application/pdf", name: file.lastPathComponent, truncated: false)
        }

        if FolderFileIntake.isImageFile(file) {
            guard size <= maxImageBytes else { throw RemoteFailure(status: 413, code: "too_large", message: "the image is too large to send to the phone") }
            guard let data = try? Data(contentsOf: file) else { throw RemoteFailure(status: 404, code: "not_found", message: "the Mac cannot read this file") }
            return FilePreview(data: data, contentType: RemoteResources.contentType(file.lastPathComponent), name: file.lastPathComponent, truncated: false)
        }

        guard let handle = try? FileHandle(forReadingFrom: file) else { throw RemoteFailure(status: 404, code: "not_found", message: "the Mac cannot read this file") }
        defer { try? handle.close() }
        var data = (try? handle.read(upToCount: maxTextBytes)) ?? Data()
        let truncated = size > data.count
        guard !data.contains(0) else { throw unsupported }
        // A cut inside a multi-byte character is not binary: drop up to three bytes of it.
        var trim = 0
        while String(data: data, encoding: .utf8) == nil, trim < 3, !data.isEmpty { data.removeLast(); trim += 1 }
        guard String(data: data, encoding: .utf8) != nil else { throw unsupported }
        return FilePreview(data: data, contentType: "text/plain; charset=utf-8", name: file.lastPathComponent, truncated: truncated)
    }

    /// The 415 an unplayable file gets. It names every type the phone shows, so the sheet can tell the reader what to open instead.
    package static var unsupported: RemoteFailure {
        RemoteFailure(status: 415, code: "unsupported", message: "the phone previews text files, images, PDFs and videos (mp4, mov and m4v) only")
    }
}
