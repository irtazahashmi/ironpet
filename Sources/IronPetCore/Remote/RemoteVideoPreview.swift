import Foundation

/// The part of a file one answer of the preview route holds: bytes `start...end` of `total`.
package struct ByteRange: Equatable {
    package var start: Int
    /// The last byte, included.
    package var end: Int
    package var total: Int

    /// The `Content-Range` header value.
    package var header: String { "bytes \(start)-\(end)/\(total)" }
}

/// Video files for the preview route. A video is never sent whole: each answer holds at most `maxChunkBytes` read from the file by seeking,
/// and the phone asks for the next part with an HTTP `Range` header, as a video player does.
package enum RemoteVideoPreview {
    /// The most bytes of one answer. A request for more, or for "the rest of the file", gets this many.
    package static let maxChunkBytes = 4 * 1024 * 1024

    /// The formats the phone plays, by extension. Other containers stay unsupported.
    private static let contentTypes = ["mp4": "video/mp4", "m4v": "video/x-m4v", "mov": "video/quicktime"]

    package static func contentType(for file: URL) -> String? { contentTypes[file.pathExtension.lowercased()] }

    /// What a `Range` header asks for, against a file of `size` bytes.
    package enum Request: Equatable {
        /// No header, or one that is not a single byte range. The route answers with the start of the file.
        case start
        case range(ByteRange)
        case unsatisfiable
    }

    /// Reads `bytes=a-b`, `bytes=a-` and `bytes=-n`. A header that is not valid syntax is ignored, as RFC 9110 asks. A list of ranges is
    /// answered with its first one, which the RFC allows.
    package static func parse(_ header: String?, size: Int) -> Request {
        guard let header else { return .start }
        let value = header.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes=") else { return .start }
        let first = value.dropFirst(6).split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = first.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return .start }
        var start: Int
        var end: Int
        switch (Int(parts[0]), Int(parts[1])) {
        case (nil, nil):
            // `bytes=-` or an empty value, or a number too large for Int.
            return parts[0].isEmpty && parts[1].isEmpty ? .start : .unsatisfiable
        case (nil, let suffix?):
            guard parts[0].isEmpty, suffix > 0, size > 0 else { return .unsatisfiable }
            start = max(0, size - suffix)
            end = size - 1
        case (let from?, nil):
            guard parts[1].isEmpty else { return .unsatisfiable }
            start = from
            end = size - 1
        case (let from?, let to?):
            guard to >= from else { return .start }
            start = from
            end = min(to, size - 1)
        }
        guard start < size else { return .unsatisfiable }
        end = min(end, start + maxChunkBytes - 1)
        return .range(ByteRange(start: start, end: end, total: size))
    }

    /// The bytes `rangeHeader` asks for, read with a seek so the rest of the file stays on disk. `size` is the file's size in bytes.
    package static func read(_ file: URL, size: Int, rangeHeader: String?) throws -> (data: Data, range: ByteRange) {
        guard size > 0 else { throw RemoteFailure(status: 415, code: "unsupported", message: "the video file is empty") }
        let range: ByteRange
        switch parse(rangeHeader, size: size) {
        case .start: range = ByteRange(start: 0, end: min(size, maxChunkBytes) - 1, total: size)
        case .range(let found): range = found
        case .unsatisfiable:
            throw RemoteFailure(status: 416, code: "range_not_satisfiable", message: "the range is outside the video file", headers: ["Content-Range": "bytes */\(size)"])
        }
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw RemoteFailure(status: 404, code: "not_found", message: "the Mac cannot read this file") }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(range.start))
            let data = try handle.read(upToCount: range.end - range.start + 1) ?? Data()
            // The file shrank after its size was read, so the header must not promise bytes that are gone.
            guard data.count == range.end - range.start + 1 else { throw RemoteFailure(status: 404, code: "not_found", message: "the video file changed while it was read") }
            return (data, range)
        } catch let failure as RemoteFailure {
            throw failure
        } catch {
            throw RemoteFailure(status: 404, code: "not_found", message: "the Mac cannot read this file")
        }
    }
}
