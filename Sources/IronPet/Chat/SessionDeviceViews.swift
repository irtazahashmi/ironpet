import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// Above the input while the open chat is another device's and nothing can be sent there (sync step 4c, mockup 03): why, and New
/// chat, which starts a chat on this Mac.
struct ReadOnlyNotice: View {
    let symbol: String
    let text: String
    let newChat: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .scaledFont(12)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .scaledFont(12.5)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: newChat) { Label("New chat", systemImage: SharedSymbols.newChat) }
                    .buttonStyle(.link)
                    .scaledFont(12.5)
                    .pointerCursor()
                    .accessibilityIdentifier("read-only-new-chat")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("read-only-notice")
    }
}

/// An image of a session synced from another device. It stays on that device, so the chat fetches it from there when the row shows,
/// and shows a placeholder that names the device while it cannot.
struct SyncedThumbnail: View {
    let reference: String
    let height: CGFloat
    let load: (String) async throws -> Data
    /// Whether the session's device is reachable now. A placeholder loads again when it becomes reachable.
    var reachable = false

    @State private var image: NSImage?
    @State private var failure: String?

    var body: some View {
        SwiftUI.Group {
            if let image = image ?? SyncedImageCache.image(reference) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
            } else {
                HStack(spacing: 6) {
                    if failure == nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: SharedSymbols.imageElsewhere).foregroundStyle(.secondary)
                    }
                    Text(failure ?? "Loading the image…")
                        .scaledFont(11.5)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(maxWidth: 220, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 48)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
                .accessibilityIdentifier("synced-image-placeholder")
            }
        }
        .task(id: "\(reference) \(reachable)") {
            guard SyncedImageCache.image(reference) == nil, image == nil else { return }
            failure = nil
            do {
                let data = try await load(reference)
                guard let loaded = NSImage(data: data) else {
                    failure = "The image could not be read."
                    return
                }
                SyncedImageCache.keep(loaded, for: reference)
                image = loaded
            } catch {
                failure = (error as? APIError)?.message ?? error.localizedDescription
            }
        }
    }
}

/// The images fetched from other devices while the app runs, so scrolling back does not fetch them again. A plain map that starts
/// again when full, as `ThumbnailCache` does.
@MainActor
enum SyncedImageCache {
    private static let capacity = 32
    private static var images: [String: NSImage] = [:]

    static func image(_ reference: String) -> NSImage? { images[reference] }

    static func keep(_ image: NSImage, for reference: String) {
        if images.count >= capacity { images.removeAll() }
        images[reference] = image
    }
}
