import IronPetKit
import PDFKit
import SwiftUI
import UIKit

/// Opens a Mac file preview for an absolute path. The live chat sets it, and a view without it draws paths as plain text, so a saved
/// thread does not show links that go nowhere.
private struct OpenFilePathKey: EnvironmentKey {
    static let defaultValue: ((String) -> Void)? = nil
}

extension EnvironmentValues {
    var openFilePath: ((String) -> Void)? {
        get { self[OpenFilePathKey.self] }
        set { self[OpenFilePathKey.self] = newValue }
    }
}

extension AttributedString {
    /// Links every file path in the text to a preview. The phone cannot tell whether a path exists, so each one is a link, and the Mac
    /// answers a tap with the file or the reason it will not show it. A named markdown link to a Mac file gets the same preview link,
    /// and any other markdown link is left alone.
    func linkingFilePaths(_ enabled: Bool) -> AttributedString {
        guard enabled else { return self }
        var result = self
        for run in runs {
            guard let target = run.link, let path = ChatFilePaths.path(fromLinkTarget: target), let url = ChatFilePaths.link(forPath: path) else { continue }
            result[run.range].link = url
        }
        let plain = String(result.characters)
        guard plain.contains("/") else { return result }
        var plainIndex = plain.startIndex
        var resultIndex = result.startIndex
        var offset = 0
        for match in ChatFilePaths.detect(in: plain, home: nil) {
            let lower = offset + plain.distance(from: plainIndex, to: match.range.lowerBound)
            let upper = lower + plain.distance(from: match.range.lowerBound, to: match.range.upperBound)
            let a = result.characters.index(resultIndex, offsetBy: lower - offset)
            let b = result.characters.index(a, offsetBy: upper - lower)
            plainIndex = match.range.upperBound
            resultIndex = b
            offset = upper
            guard result[a..<b].runs.allSatisfy({ $0.link == nil }), let url = ChatFilePaths.link(forPath: match.path) else { continue }
            result[a..<b].link = url
            result[a..<b].underlineStyle = .single
        }
        return result
    }
}

/// A path the reader tapped, as a sheet item.
struct FilePreviewTarget: Identifiable, Hashable {
    let path: String
    /// The thread the path was tapped in. The Mac also opens a file that thread mentions outside the chat's folders.
    var thread: String?
    var agentId: String?
    var id: String { path }
}

/// A previewed file written to a temporary folder under its real name, so the share sheet offers Save to Files and AirDrop for that name.
enum PreviewShareFile {
    static func write(name: String, data: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("preview-share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent((name as NSString).lastPathComponent.isEmpty ? "file" : (name as NSString).lastPathComponent)
        try data.write(to: url)
        return url
    }
}

/// Every page of a PDF, scrolled and pinched like any PDF.
struct PDFPreview: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}

/// The images of a folder, opened at one of them so a swipe shows the next.
struct FolderImages: Hashable {
    var paths: [String]
    var index: Int
    var thread: String?
    var agentId: String?
}

/// The Mac's preview of a file or a folder. The sheet holds a navigation stack, so a folder opens its subfolders, files and images in place.
struct FilePreviewSheet: View {
    let client: IronPetClient
    let target: FilePreviewTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FilePreviewScreen(client: client, target: target, isRoot: true)
                .navigationDestination(for: FilePreviewTarget.self) { FilePreviewScreen(client: client, target: $0, isRoot: false) }
                .navigationDestination(for: FolderImages.self) { FolderImagePager(client: client, images: $0) }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("file-preview-done") }
                }
        }
        .accessibilityIdentifier("file-preview")
    }
}

/// One file or folder of the preview: its text, rendered markdown or HTML, the image, the PDF, the video or the entries of a folder.
/// When the Mac refuses, its reason is the content.
struct FilePreviewScreen: View {
    let client: IronPetClient
    let target: FilePreviewTarget
    let isRoot: Bool

    private enum Phase {
        case loading
        case text(String, truncated: Bool)
        case image(UIImage)
        case pdf(PDFDocument)
        case video(VideoSource)
        case folder(RemoteFolderListing)
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var shareURL: URL?
    @State private var sharedVideo: SharedVideo?
    @State private var isMarkdown = false
    @State private var isHTML = false
    @State private var showSource = false

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView("Asking the Mac").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .text(let text, let truncated):
                if isHTML, !showSource, !text.isEmpty {
                    HTMLPreview(html: text).accessibilityIdentifier("file-preview-html")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if isMarkdown, !showSource, !text.isEmpty {
                                MarkdownBody(text: text).frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("file-preview-markdown")
                            } else {
                                Text(text.isEmpty ? "The file is empty." : text)
                                    .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier("file-preview-text")
                            }
                            if truncated {
                                Text("Showing the start of the file.").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("file-preview-truncated")
                            }
                        }
                        .padding()
                    }
                }
            case .image(let image):
                ZoomableImage(image: image, label: "Image \((target.path as NSString).lastPathComponent)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped().accessibilityIdentifier("file-preview-image")
            case .pdf(let document):
                PDFPreview(document: document).accessibilityIdentifier("file-preview-pdf")
            case .video(let source):
                VideoPreview(source: source) { phase = .failed($0) }.accessibilityIdentifier("file-preview-video")
            case .folder(let listing):
                FolderList(listing: listing, target: target)
            case .failed(let reason):
                ContentUnavailableView {
                    Label("Cannot show this file", systemImage: "doc.questionmark")
                } description: {
                    Text(reason).accessibilityIdentifier("file-preview-error")
                }
            }
        }
        .navigationTitle((target.path as NSString).lastPathComponent.isEmpty ? "/" : (target.path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let shareURL {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: shareURL) { Label("Share", systemImage: "square.and.arrow.up") }.accessibilityIdentifier("file-preview-share")
                }
            }
            if let sharedVideo {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: sharedVideo, preview: SharePreview((target.path as NSString).lastPathComponent)) { Label("Share", systemImage: "square.and.arrow.up") }
                        .accessibilityIdentifier("file-preview-share")
                }
            }
            if isMarkdown || isHTML {
                ToolbarItem(placement: .primaryAction) {
                    Button(showSource ? (isHTML ? "Page" : "Rendered") : "Source") { showSource.toggle() }.accessibilityIdentifier("file-preview-source-toggle")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text(target.path).font(.caption2).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                .padding(.horizontal).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
                .accessibilityIdentifier("file-preview-path")
        }
        .task { await load() }
        // The shared copy lives in its own temporary folder, so leaving the screen removes the folder.
        .onDisappear {
            if let shareURL { try? FileManager.default.removeItem(at: shareURL.deletingLastPathComponent()) }
            if let sharedVideo { try? FileManager.default.removeItem(at: sharedVideo.folder) }
        }
    }

    private func load() async {
        do {
            // The one-byte range makes a video answer with its size and nothing more. The Mac sends every other kind of file whole.
            let preview = try await client.filePreview(path: target.path, thread: target.thread, agentId: target.agentId, bytes: 0..<1)
            if preview.isVideo {
                phase = Self.videoPhase(forVideo: preview, client: client, target: target)
                // The copy is made when the reader taps Share and picks a destination, not now.
                if let total = preview.totalBytes, total > 0 { sharedVideo = SharedVideo(client: client, target: target, totalBytes: total) }
                return
            }
            // A cut text file is not the file, so it is not offered under the file's name.
            shareURL = preview.truncated ? nil : try? PreviewShareFile.write(name: preview.name, data: preview.data)
            isMarkdown = preview.isMarkdown && preview.text != nil
            isHTML = preview.isHTML && preview.text != nil
            if preview.isPDF {
                if let document = PDFDocument(data: preview.data), document.pageCount > 0 { phase = .pdf(document) } else { phase = .failed("The PDF could not be opened.") }
            } else if preview.isImage {
                if let image = PastedImage.thumbnail(from: preview.data, longSide: 3000) { phase = .image(image) } else { phase = .failed("The image could not be decoded.") }
            } else if let text = preview.text {
                phase = .text(text, truncated: preview.truncated)
            } else {
                phase = .failed(Self.unsupportedMessage)
            }
        } catch ClientError.api(_, "is_folder", _) {
            await loadFolder()
        } catch ClientError.api(_, _, let message) {
            phase = .failed(message.prefix(1).uppercased() + message.dropFirst())
        } catch {
            phase = .failed(PlainError.message(for: error))
        }
    }

    /// The sheet's text for a file it cannot show. It names the types the Mac sends and the phone shows.
    static let unsupportedMessage = "The phone previews text files, images, PDFs and videos (mp4, mov and m4v) only."

    private static func videoPhase(forVideo preview: RemoteFilePreview, client: IronPetClient, target: FilePreviewTarget) -> Phase {
        guard let total = preview.totalBytes, total > 0 else { return .failed("The Mac did not say how long the video is. Update ironpet on the Mac.") }
        return .video(VideoSource(client: client, target: target, totalBytes: total, contentType: preview.contentType))
    }

    private func loadFolder() async {
        do {
            phase = .folder(try await client.folderListing(path: target.path, thread: target.thread, agentId: target.agentId))
        } catch ClientError.api(_, _, let message) {
            phase = .failed(message.prefix(1).uppercased() + message.dropFirst())
        } catch {
            phase = .failed(PlainError.message(for: error))
        }
    }
}

/// The entries of a folder: a row for the parent folder, then subfolders, then files, each with its kind, size and date.
private struct FolderList: View {
    let listing: RemoteFolderListing
    let target: FilePreviewTarget

    private func child(_ path: String) -> FilePreviewTarget { FilePreviewTarget(path: path, thread: target.thread, agentId: target.agentId) }

    private var parent: String? {
        let up = (listing.path as NSString).deletingLastPathComponent
        return listing.path == "/" || up.isEmpty ? nil : up
    }

    var body: some View {
        List {
            if let parent {
                NavigationLink(value: child(parent)) { Label("Parent folder", systemImage: "arrow.up.left") }.accessibilityIdentifier("folder-parent")
            }
            ForEach(listing.entries) { entry in
                link(entry).accessibilityIdentifier("folder-entry-\(entry.name)")
            }
            if listing.entries.isEmpty {
                Text("The folder is empty.").foregroundStyle(.secondary).accessibilityIdentifier("folder-empty")
            }
        }
        .listStyle(.plain)
        .accessibilityIdentifier("file-preview-folder")
    }

    /// A picture opens in the pager of the folder's pictures. Anything else opens by itself.
    @ViewBuilder private func link(_ entry: RemoteFolderEntry) -> some View {
        if entry.isImage {
            let images = listing.entries.filter(\.isImage)
            NavigationLink(value: FolderImages(paths: images.map(listing.path(of:)), index: images.firstIndex(of: entry) ?? 0, thread: target.thread, agentId: target.agentId)) { row(entry) }
        } else {
            NavigationLink(value: child(listing.path(of: entry))) { row(entry) }
        }
    }

    private func row(_ entry: RemoteFolderEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isFolder ? "folder" : (entry.isImage ? "photo" : "doc")).foregroundStyle(entry.isFolder ? Color.accentColor : .secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).lineLimit(1).truncationMode(.middle)
                Text(Self.detail(entry)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    static func detail(_ entry: RemoteFolderEntry) -> String {
        var parts = [entry.isFolder ? "Folder" : "File"]
        if let size = entry.size { parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) }
        if let modified = entry.modified { parts.append(modified.formatted(date: .abbreviated, time: .shortened)) }
        return parts.joined(separator: ", ")
    }
}

/// The pictures of one folder, one per page. A swipe shows the next one, and each page zooms like a chat photo.
private struct FolderImagePager: View {
    let client: IronPetClient
    let images: FolderImages
    @State private var selection: Int

    init(client: IronPetClient, images: FolderImages) {
        self.client = client
        self.images = images
        _selection = State(initialValue: images.index)
    }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(Array(images.paths.enumerated()), id: \.offset) { index, path in
                FolderImagePage(client: client, path: path, thread: images.thread, agentId: images.agentId).tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .background(Color.black.ignoresSafeArea())
        .navigationTitle((images.paths[selection] as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("folder-image-pager")
    }
}

private struct FolderImagePage: View {
    let client: IronPetClient
    let path: String
    let thread: String?
    let agentId: String?
    @State private var image: UIImage?
    @State private var failure: String?

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image, label: "Image \((path as NSString).lastPathComponent)").accessibilityIdentifier("folder-image")
            } else if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.white).padding()
            } else {
                ProgressView().tint(.white)
            }
        }
        .task {
            do {
                let preview = try await client.filePreview(path: path, thread: thread, agentId: agentId)
                if let decoded = PastedImage.thumbnail(from: preview.data, longSide: 3000) { image = decoded } else { failure = "The image could not be decoded." }
            } catch ClientError.api(_, _, let message) {
                failure = message.prefix(1).uppercased() + message.dropFirst()
            } catch {
                failure = PlainError.message(for: error)
            }
        }
    }
}
