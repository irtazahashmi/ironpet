import Foundation
import Testing
@testable import IronPetCore

@Suite final class ChatPreviewRootsTests {
    private var made: [URL] = []

    deinit { for url in made { try? FileManager.default.removeItem(at: url) } }

    private func temp(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("roots-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        made.append(url)
        return url.resolvingSymlinksInPath()
    }

    private func settings(_ dir: URL, _ directories: [String], _ name: String = "settings.json") throws {
        let claude = dir.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let json = try JSONSerialization.data(withJSONObject: ["permissions": ["additionalDirectories": directories]])
        try json.write(to: claude.appendingPathComponent(name))
    }

    @Test func claudeSettingsAddExtraFoldersAndTheFileResolves() throws {
        let home = try temp("home"), a = try temp("a"), b = try temp("b")
        try settings(home, ["/", b.path])
        let file = b.appendingPathComponent("note.md")
        try "hi".write(to: file, atomically: true, encoding: .utf8)
        let roots = ChatPreviewRoots.compute(folder: a.path, agentId: "claude", home: home.path, extraFolders: [])
        #expect(roots.contains(b.path))
        #expect(try RemoteFilePreview.resolve(file.path, inside: roots, home: home.path) == file)
    }

    @Test func projectSettingsAndRelativePathsResolveAgainstTheFolder() throws {
        let home = try temp("home"), a = try temp("a")
        try settings(a, ["../sibling", "sub"], "settings.local.json")
        let roots = ChatPreviewRoots.compute(folder: a.path, agentId: "claude", home: home.path, extraFolders: [])
        #expect(roots.contains(a.path + "/../sibling"))
        #expect(roots.contains(a.path + "/sub"))
    }

    @Test func otherAgentsIgnoreClaudeSettings() throws {
        let home = try temp("home"), a = try temp("a"), b = try temp("b")
        try settings(home, [b.path])
        let extra = try temp("extra")
        let roots = ChatPreviewRoots.compute(folder: a.path, agentId: "cursor", home: home.path, extraFolders: [extra])
        #expect(roots == [a.path, extra.path])
    }

    @Test func malformedSettingsAreIgnored() throws {
        let home = try temp("home"), a = try temp("a")
        let claude = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try "{ nope".write(to: claude.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        #expect(ChatPreviewRoots.compute(folder: a.path, agentId: "claude", home: home.path, extraFolders: []) == [a.path])
    }

    @Test func scratchRecentRootAndHomeAreNotRoots() throws {
        let home = try temp("home")
        try settings(home, ["/", home.path, "~"])
        let roots = ChatPreviewRoots.compute(folder: ChatSession.scratchWorkspace.path, agentId: "claude", home: home.path, extraFolders: [])
        #expect(roots.isEmpty)
    }

    @Test func ironPetExtraFoldersAreRoots() throws {
        let a = try temp("a")
        let roots = ChatPreviewRoots.compute(folder: a.path, agentId: "cursor", home: "/nonexistent")
        #expect(roots.contains(Paths.screenshots.path))
    }

    private static let secretMessage = "the Mac does not send keys or .env files to the phone"

    private func refusal(_ path: String, home: String = NSHomeDirectory()) -> RemoteFailure? {
        do { _ = try RemoteFilePreview.resolve(path, home: home); return nil } catch let failure as RemoteFailure { return failure } catch { return nil }
    }

    @Test func aFileOutsideTheChatFolderResolves() throws {
        let home = try temp("home")
        let file = home.appendingPathComponent(".local/state/x/REPORT.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "report".write(to: file, atomically: true, encoding: .utf8)
        #expect(try RemoteFilePreview.resolve(file.path, home: home.path) == file)
        #expect(try RemoteFilePreview.resolve("~/.local/state/x/REPORT.md", home: home.path) == file)
        #expect(try String(data: RemoteFilePreview.read(file).data, encoding: .utf8) == "report")
    }

    @Test func aPDFOutsideTheChatFolderResolvesAndReadsAsPDF() throws {
        let c = try temp("c")
        let pdf = c.appendingPathComponent("report.pdf")
        try Data("%PDF-1.4\n%%EOF".utf8).write(to: pdf)
        let preview = try RemoteFilePreview.read(RemoteFilePreview.resolve(pdf.path))
        #expect(preview.contentType == "application/pdf")
        #expect(preview.name == "report.pdf")
    }

    @Test func secretsAreRefusedWhetherOrTheyExist() throws {
        let home = try temp("home"), c = try temp("c")
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try "x".write(to: ssh.appendingPathComponent("id_ed25519"), atomically: true, encoding: .utf8)
        try "x".write(to: c.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let paths = [
            "~/.ssh/id_ed25519", ssh.path + "/id_ed25519", ssh.path + "/missing", "~/.SSH/ID_ED25519", c.path + "/.env", c.path + "/.ENV", c.path + "/.env.local",
            c.path + "/missing.pem", home.path + "/.aws/credentials", home.path + "/.gnupg/x", home.path + "/.kube/config", home.path + "/.docker/config.json",
            home.path + "/.ironpet/token", home.path + "/Library/Keychains/login.keychain-db", home.path + "/Library/Keychains/x",
        ]
        for path in paths {
            let failure = refusal(path, home: home.path)
            #expect(failure?.status == 403, "\(path)")
            #expect(failure?.code == "forbidden", "\(path)")
            #expect(failure?.message == Self.secretMessage, "\(path)")
        }
    }

    @Test func aLinkNamedLikeAnOrdinaryFileThatPointsIntoSshIsRefused() throws {
        let home = try temp("home"), c = try temp("c")
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        let target = ssh.appendingPathComponent("config")
        try "Host x".write(to: target, atomically: true, encoding: .utf8)
        let link = c.appendingPathComponent("notes.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let failure = refusal(link.path, home: home.path)
        #expect(failure?.status == 403)
        #expect(failure?.message == Self.secretMessage)
    }

    @Test func badPathsAreRefusedAsNotAbsolute() {
        for path in ["", "   ", "relative/a.md", "a.md", "/tmp/a\0b"] {
            let failure = refusal(path)
            #expect(failure?.status == 400, "\(path)")
            #expect(failure?.message == "a file path must be absolute", "\(path)")
        }
    }

    // MARK: The roots variant that `files_read` uses

    private func rootsRefusal(_ path: String, roots: [String]) -> RemoteFailure? {
        do { _ = try RemoteFilePreview.resolve(path, inside: roots); return nil } catch let failure as RemoteFailure { return failure } catch { return nil }
    }

    @Test func theRootsVariantRefusesAFileOutsideTheRootsAndAMissingOneAlike() throws {
        let a = try temp("a"), c = try temp("c")
        let real = c.appendingPathComponent("real.md"), missing = c.appendingPathComponent("missing.md")
        try "x".write(to: real, atomically: true, encoding: .utf8)
        let first = rootsRefusal(real.path, roots: [a.path]), second = rootsRefusal(missing.path, roots: [a.path])
        #expect(first?.status == 403)
        #expect(first?.message == "files_read reads only files inside the folders the Mac's chat works in")
        #expect(first == second)
    }

    @Test func theRootsVariantOpensAFileInsideARootAndRefusesSecretsThereFirst() throws {
        let a = try temp("a")
        let ok = a.appendingPathComponent("ok.md"), env = a.appendingPathComponent(".env")
        try "x".write(to: ok, atomically: true, encoding: .utf8)
        try "x".write(to: env, atomically: true, encoding: .utf8)
        #expect(rootsRefusal(ok.path, roots: [a.path]) == nil)
        #expect(rootsRefusal(env.path, roots: [a.path])?.message == Self.secretMessage)
        #expect(rootsRefusal("/etc/hosts", roots: [a.path])?.status == 403)
    }

    @Test func theRootsVariantResolvesLinksBeforeCheckingTheRoots() throws {
        let a = try temp("a"), c = try temp("c")
        let target = c.appendingPathComponent("other.md")
        try "x".write(to: target, atomically: true, encoding: .utf8)
        let link = a.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(rootsRefusal(link.path, roots: [a.path])?.status == 403)
    }

    @Test func aPDFOverTheLimitOrWithoutTheHeaderIsNotSent() throws {
        let c = try temp("c")
        let fake = c.appendingPathComponent("fake.pdf")
        try "not a pdf".write(to: fake, atomically: true, encoding: .utf8)
        do { _ = try RemoteFilePreview.read(fake); Issue.record("expected refusal") } catch let failure as RemoteFailure { #expect(failure.status == 415) }

        // A sparse file one byte over the limit is refused before it is read.
        let big = c.appendingPathComponent("big.pdf")
        try Data("%PDF".utf8).write(to: big)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(RemoteFilePreview.maxPDFBytes + 1))
        try handle.close()
        do { _ = try RemoteFilePreview.read(big); Issue.record("expected refusal") } catch let failure as RemoteFailure { #expect(failure.status == 413) }
    }
}
