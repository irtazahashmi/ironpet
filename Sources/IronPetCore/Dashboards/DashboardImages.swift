import Foundation

/// Which local file an `Image({ path })` may show. The path is relative to the dashboard's own folder and the file it names must
/// stay inside that folder after `..` and symbolic links are resolved, so a script cannot read another file of the user's.
package enum DashboardImages {
    /// The most bytes of one image, the same limit as a file preview.
    package static let maxBytes = RemoteFilePreview.maxImageBytes

    package static func resolve(_ path: String, in folder: URL) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\0") else { return nil }
        let base = folder.standardizedFileURL.resolvingSymlinksInPath()
        let file = folder.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(base.path + "/") else { return nil }
        // The manifest and storage are not images, and a pipe or device would block the read.
        guard FolderFileIntake.isImageFile(file), let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= maxBytes else { return nil }
        return file
    }
}
