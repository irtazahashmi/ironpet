import Foundation
import Testing
@testable import IronPetCore

@Suite struct VideoPreviewTests {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    private func video(_ name: String = "clip.mp4", bytes: Int = 1000) throws -> URL {
        let file = try temp().appendingPathComponent(name)
        try Data((0..<bytes).map { UInt8($0 % 251) }).write(to: file)
        return file
    }

    @Test func mp4MovAndM4vAreServedWithTheirContentTypes() throws {
        for (name, type) in [("a.mp4", "video/mp4"), ("a.MOV", "video/quicktime"), ("a.m4v", "video/x-m4v")] {
            let preview = try RemoteFilePreview.read(try video(name))
            #expect(preview.contentType == type)
            #expect(preview.byteRange == ByteRange(start: 0, end: 999, total: 1000))
        }
    }

    @Test func aRangeGetsThoseBytesAndAContentRange() throws {
        let preview = try RemoteFilePreview.read(try video(), rangeHeader: "bytes=100-199")
        #expect(preview.data == Data((100..<200).map { UInt8($0 % 251) }))
        #expect(preview.byteRange?.header == "bytes 100-199/1000")
    }

    @Test func anOpenEndedRangeAndASuffixRangeReachTheEnd() throws {
        let file = try video()
        #expect(try RemoteFilePreview.read(file, rangeHeader: "bytes=990-").byteRange?.header == "bytes 990-999/1000")
        #expect(try RemoteFilePreview.read(file, rangeHeader: "bytes=-10").byteRange?.header == "bytes 990-999/1000")
        #expect(try RemoteFilePreview.read(file, rangeHeader: "bytes=-5000").byteRange?.header == "bytes 0-999/1000")
        #expect(try RemoteFilePreview.read(file, rangeHeader: "bytes=500-9999").byteRange?.header == "bytes 500-999/1000")
    }

    @Test func aRangeBeyondTheFileIs416WithTheSizeInContentRange() throws {
        let file = try video()
        for header in ["bytes=1000-", "bytes=5000-6000", "bytes=-0"] {
            do { _ = try RemoteFilePreview.read(file, rangeHeader: header); Issue.record("expected 416 for \(header)") } catch let failure as RemoteFailure {
                #expect(failure.status == 416)
                #expect(failure.headers["Content-Range"] == "bytes */1000")
            }
        }
    }

    @Test func aHeaderThatIsNotARangeIsIgnored() throws {
        let file = try video()
        for header in ["items=0-5", "bytes=abc", "bytes=5-2", "bytes=", nil] {
            #expect(try RemoteFilePreview.read(file, rangeHeader: header).byteRange == ByteRange(start: 0, end: 999, total: 1000))
        }
    }

    @Test func aListOfRangesIsAnsweredWithTheFirst() throws {
        #expect(try RemoteFilePreview.read(try video(), rangeHeader: "bytes=0-9, 20-29").byteRange?.header == "bytes 0-9/1000")
    }

    @Test func oneAnswerNeverHoldsMoreThanTheChunkLimit() throws {
        let size = RemoteVideoPreview.maxChunkBytes * 2 + 123
        let file = try video(bytes: size)
        let open = try RemoteFilePreview.read(file, rangeHeader: "bytes=0-")
        #expect(open.data.count == RemoteVideoPreview.maxChunkBytes)
        #expect(open.byteRange?.total == size)
        #expect(try RemoteFilePreview.read(file).data.count == RemoteVideoPreview.maxChunkBytes)
        #expect(try RemoteFilePreview.read(file, rangeHeader: "bytes=0-\(size - 1)").data.count == RemoteVideoPreview.maxChunkBytes)
    }

    // NTFS makes no sparse file by truncating, so on Windows the 500 MB file is real, and the first reads of it are slow on the runner's disk.
    @Test(.enabled(if: !runsOnWindows, "NTFS does not create sparse files by truncating")) func aRangeOnALargeSparseFileReadsOnlyTheRequestedBytes() throws {
        // 500 MB with no data on disk. Reading all of it into memory would take far longer than a seek and one chunk.
        let file = try temp().appendingPathComponent("big.mp4")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        let size = 500 * 1024 * 1024
        try handle.truncate(atOffset: UInt64(size))
        try handle.seek(toOffset: UInt64(size - 4))
        try handle.write(contentsOf: Data([1, 2, 3, 4]))
        try handle.close()

        let start = Date()
        let tail = try RemoteFilePreview.read(file, rangeHeader: "bytes=\(size - 4)-")
        let middle = try RemoteFilePreview.read(file, rangeHeader: "bytes=\(size / 2)-")
        let elapsed = Date().timeIntervalSince(start)
        #expect(tail.data == Data([1, 2, 3, 4]))
        #expect(middle.data.count == RemoteVideoPreview.maxChunkBytes)
        #expect(middle.byteRange?.total == size)
        #expect(elapsed < 1, "two range reads took \(elapsed) s")
    }

    @Test func aVideoOutsideTheChatFolderResolvesAndAKeyNamedLikeOneIsRefused() throws {
        let outside = try video()
        #expect(try RemoteFilePreview.resolve(outside.path) == outside)
        let dir = try temp()
        let key = dir.appendingPathComponent("clip.mp4.pem")
        do { _ = try RemoteFilePreview.resolve(key.path); Issue.record("expected refusal") } catch let failure as RemoteFailure {
            #expect(failure.status == 403)
        }
    }

    @Test func anUnsupportedFileNamesTheTypesThePhoneShows() throws {
        let file = try temp().appendingPathComponent("a.bin")
        try Data([0, 1, 2]).write(to: file)
        do { _ = try RemoteFilePreview.read(file); Issue.record("expected refusal") } catch let failure as RemoteFailure {
            #expect(failure.status == 415)
            #expect(failure.message == "the phone previews text files, images, PDFs and videos (mp4, mov and m4v) only")
        }
    }

    @Test func anEmptyVideoIsRefusedWithItsCause() throws {
        let file = try temp().appendingPathComponent("empty.mp4")
        try Data().write(to: file)
        do { _ = try RemoteFilePreview.read(file); Issue.record("expected refusal") } catch let failure as RemoteFailure {
            #expect(failure.status == 415)
            #expect(failure.message == "the video file is empty")
        }
    }
}
