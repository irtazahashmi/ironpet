import AppKit
import IronPetCore
import IronPetMacServer

/// The clipboard for a captured picture or video file. The first write of a request keeps what was there. When the request ends the old contents come
/// back, unless something else wrote to the clipboard after the capture, which is left alone.
package final class LiveDesktopClipboard: DesktopClipboard, @unchecked Sendable {
    private let board: NSPasteboard
    private let lock = NSLock()
    private var before: PasteboardSnapshot?
    private var countAfterWrite: Int?

    package init(board: NSPasteboard = .general) { self.board = board }

    package func put(png: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if before == nil { before = PasteboardSnapshot(board) }
        board.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        let written = board.writeObjects([item])
        countAfterWrite = board.changeCount
        return written
    }

    /// The file as a file URL (`public.file-url`), which chat and mail apps attach when pasted.
    package func put(file: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if before == nil { before = PasteboardSnapshot(board) }
        board.clearContents()
        let written = board.writeObjects([file as NSURL])
        countAfterWrite = board.changeCount
        return written
    }

    package func restoreIfUnchanged() {
        lock.lock()
        defer { lock.unlock() }
        guard let snapshot = before, let count = countAfterWrite else { return }
        before = nil
        countAfterWrite = nil
        guard board.changeCount == count else { return }
        snapshot.restore(to: board)
    }
}
