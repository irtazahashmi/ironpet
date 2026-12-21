import Foundation
import Testing
@testable import IronPetCore

@Suite struct FolderListingTests {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("listing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    @Test func foldersComeFirstThenFilesEachByNameWithSizeAndDate() throws {
        let dir = try temp()
        for name in ["b.txt", "A.md", "img10.png", "img2.png"] { try Data(repeating: 1, count: 5).write(to: dir.appendingPathComponent(name)) }
        for name in ["zeta", "alpha"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: false) }
        let listing = try RemoteFilePreview.list(dir)
        #expect(listing.path == dir.path)
        #expect(listing.entries.map(\.name) == ["alpha", "zeta", "A.md", "b.txt", "img2.png", "img10.png"])
        #expect(listing.entries.map(\.isFolder) == [true, true, false, false, false, false])
        #expect(listing.entries[0].size == nil)
        #expect(listing.entries[2].size == 5)
        #expect(listing.entries[2].modified != nil)
    }

    @Test func hiddenEntriesKeysAndEnvFilesAreLeftOut() throws {
        let dir = try temp()
        for name in [".hidden", ".env", "server.pem", "id_rsa", "notes.txt"] { try Data("x".utf8).write(to: dir.appendingPathComponent(name)) }
        #expect(try RemoteFilePreview.list(dir).entries.map(\.name) == ["notes.txt"])
    }

    @Test func aFileAndAMissingFolderAreRefused() throws {
        let dir = try temp()
        let file = dir.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)
        do { _ = try RemoteFilePreview.list(file); Issue.record("expected refusal") } catch let failure as RemoteFailure { #expect(failure.status == 400) }
        do { _ = try RemoteFilePreview.list(dir.appendingPathComponent("gone")); Issue.record("expected refusal") } catch let failure as RemoteFailure { #expect(failure.status == 404) }
    }

    @Test func aPreviewOfAFolderAnswersWithTheFolderCode() throws {
        let dir = try temp()
        do { _ = try RemoteFilePreview.read(dir); Issue.record("expected refusal") } catch let failure as RemoteFailure {
            #expect(failure.status == 400)
            #expect(failure.code == RemoteFilePreview.folderCode)
            #expect(failure.message == "this is a folder, not a file")
        }
    }

    @Test func aSecretFolderIsRefusedLikeASecretFile() throws {
        let home = try temp()
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        func refusal(_ path: String) -> RemoteFailure? {
            do { _ = try RemoteFilePreview.resolve(path, home: home.path); return nil } catch let failure as RemoteFailure { return failure } catch { return nil }
        }
        // The listing and the preview both start from `resolve`, so a secret folder gets the same refusal as a file in it.
        #expect(refusal(ssh.path) == refusal(ssh.path + "/id_rsa"))
        #expect(refusal(ssh.path)?.status == 403)
        #expect(refusal(ssh.path)?.message == "the Mac does not send keys or .env files to the phone")
    }

    @Test func fiveHundredEntriesListWithinTwoSeconds() throws {
        let dir = try temp()
        for index in 0..<500 { try Data("x".utf8).write(to: dir.appendingPathComponent("file-\(index).txt")) }
        let start = Date()
        let listing = try RemoteFilePreview.list(dir)
        #expect(listing.entries.count == 500)
        #expect(Date().timeIntervalSince(start) < 2)
    }
}
