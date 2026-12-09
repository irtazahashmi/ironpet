import AVFoundation
import AVKit
import IronPetKit
import SwiftUI
import UniformTypeIdentifiers

/// Feeds AVPlayer a video that lives on the Mac. AVPlayer cannot add the app's bearer token to its own requests, so the asset uses a
/// custom URL scheme and this delegate answers each of the player's byte requests with `IronPetClient.filePreview(bytes:)`. That call
/// goes through the paired client's session: the same token, certificate pin and address (local or relay) as every other call. Nothing
/// is written to disk, and the Mac sends the file in parts of at most 4 MiB.
final class VideoSource: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "ironpet-video"
    /// The bytes asked for per request. Small enough that playback starts after the first part, large enough to keep a request's cost low.
    static let partBytes = 1024 * 1024

    private let client: IronPetClient
    private let target: FilePreviewTarget
    let totalBytes: Int
    let contentType: String
    private let queue = DispatchQueue(label: "ironpet.video-source")
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var failure: Error?

    init(client: IronPetClient, target: FilePreviewTarget, totalBytes: Int, contentType: String) {
        self.client = client
        self.target = target
        self.totalBytes = totalBytes
        self.contentType = contentType
    }

    /// The last error a request to the Mac ended with, so the sheet can name it when the player only reports that loading failed.
    var fetchError: Error? { lock.withLock { failure } }

    func makeAsset() -> AVURLAsset {
        // The extension tells AVFoundation the container before the first byte arrives.
        let name = (target.path as NSString).pathExtension
        let asset = AVURLAsset(url: URL(string: "\(Self.scheme)://preview/video.\(name.isEmpty ? "mp4" : name)")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    /// The type identifier AVFoundation wants for a content type the Mac sent.
    static func uti(for contentType: String) -> String {
        switch contentType {
        case "video/quicktime": return "com.apple.quicktime-movie"
        case "video/x-m4v": return "com.apple.m4v-video"
        default: return "public.mpeg-4"
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url?.scheme == Self.scheme else { return false }
        let key = ObjectIdentifier(request)
        let task = Task { [self] in
            do {
                try await answer(request)
                request.finishLoading()
            } catch is CancellationError {
                // The player cancelled the request and has already moved on.
            } catch {
                lock.withLock { failure = error }
                request.finishLoading(with: error)
            }
            lock.withLock { tasks[key] = nil }
        }
        lock.withLock { tasks[key] = task }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        let task = lock.withLock { tasks.removeValue(forKey: ObjectIdentifier(request)) }
        task?.cancel()
    }

    private func answer(_ request: AVAssetResourceLoadingRequest) async throws {
        if let info = request.contentInformationRequest {
            info.contentType = Self.uti(for: contentType)
            info.contentLength = Int64(totalBytes)
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { return }
        var position = Int(data.requestedOffset)
        let end = data.requestsAllDataToEndOfResource ? totalBytes : min(totalBytes, position + data.requestedLength)
        while position < end {
            try Task.checkCancellation()
            let part = try await client.filePreview(path: target.path, thread: target.thread, agentId: target.agentId, bytes: position..<min(end, position + Self.partBytes))
            guard !part.data.isEmpty else { throw ClientError.invalidResponse }
            data.respond(with: part.data)
            position += part.data.count
        }
    }
}

/// The words the sheet shows when a video does not play.
enum VideoFailure {
    static func message(playerError: Error?, fetchError: Error?) -> String {
        if let fetchError {
            if case ClientError.api(_, _, let message) = fetchError { return message.prefix(1).uppercased() + message.dropFirst() }
            return PlainError.message(for: fetchError)
        }
        if let code = (playerError as NSError?)?.code, [AVError.decoderNotFound.rawValue, AVError.decodeFailed.rawValue, AVError.formatUnsupported.rawValue, AVError.contentIsUnavailable.rawValue].contains(code) {
            return "This video uses a codec or format the iPhone cannot play."
        }
        return "The video could not be played."
    }
}

/// The system player for one video. The controls give play, pause, scrubbing and full screen. The audio session is `playback`, so the
/// sound plays with the silent switch on, as in any video app.
struct VideoPreview: View {
    let source: VideoSource
    let onFailure: (String) -> Void
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player).ignoresSafeArea(edges: .bottom)
            } else {
                Color.black
            }
        }
        .background(Color.black)
        .task {
            // The player activates the session when it starts. Activating the session is left to MicSession.swift (MicRecoveryTests).
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            let asset = source.makeAsset()
            // Bytes that are not a video, or a codec the phone lacks, leave the player item waiting with no error, so the asset is asked first.
            do {
                guard try await asset.load(.isPlayable) else {
                    onFailure(VideoFailure.message(playerError: NSError(domain: AVFoundationErrorDomain, code: AVError.formatUnsupported.rawValue), fetchError: source.fetchError))
                    return
                }
            } catch {
                onFailure(VideoFailure.message(playerError: error, fetchError: source.fetchError))
                return
            }
            let item = AVPlayerItem(asset: asset)
            let player = AVPlayer(playerItem: item)
            self.player = player
            player.play()
            for await status in item.publisher(for: \.status).values where status == .failed {
                onFailure(VideoFailure.message(playerError: item.error, fetchError: source.fetchError))
                return
            }
        }
        .onDisappear { player?.pause() }
    }
}

/// A video offered to the share sheet. The sheet asks for the file only when the reader picks a destination, and then the file is
/// downloaded in `VideoSource.partBytes` parts straight to disk under its real name, so a 2 GB recording never sits in memory.
struct SharedVideo: Transferable {
    let client: IronPetClient
    let target: FilePreviewTarget
    let totalBytes: Int
    /// The folder the copy is written to. The screen removes it when it goes away.
    let folder: URL

    init(client: IronPetClient, target: FilePreviewTarget, totalBytes: Int) {
        self.client = client
        self.target = target
        self.totalBytes = totalBytes
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("preview-share-\(UUID().uuidString)", isDirectory: true)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .movie) { video in SentTransferredFile(try await video.download()) }
    }

    func download() async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = (target.path as NSString).lastPathComponent
        let url = folder.appendingPathComponent(name.isEmpty ? "video.mp4" : name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var position = 0
        while position < totalBytes {
            try Task.checkCancellation()
            let part = try await client.filePreview(path: target.path, thread: target.thread, agentId: target.agentId, bytes: position..<min(totalBytes, position + VideoSource.partBytes))
            guard !part.data.isEmpty else { throw ClientError.invalidResponse }
            try handle.write(contentsOf: part.data)
            position += part.data.count
        }
        return url
    }
}
