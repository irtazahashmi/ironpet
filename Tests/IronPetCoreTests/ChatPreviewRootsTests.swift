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
        #expect(try RemoteFilePreview.resolve(file.path, roots: roots, home: home.path) == file)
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

    @Test func outsideFilesAreRefusedAndSecretsInExtraFoldersToo() throws {
        let a = try temp("a"), b = try temp("b"), c = try temp("c")
        let outside = c.appendingPathComponent("x.md")
        try "x".write(to: outside, atomically: true, encoding: .utf8)
        let secret = b.appendingPathComponent("x.pem")
        try "x".write(to: secret, atomically: true, encoding: .utf8)
        let env = b.appendingPathComponent(".env")
        try "x".write(to: env, atomically: true, encoding: .utf8)
        let roots = [a.path, b.path]
        do { _ = try RemoteFilePreview.resolve(outside.path, roots: roots); Issue.record("expected refusal") } catch let failure as RemoteFailure {
            #expect(failure.status == 403)
            #expect(failure.message == "the Mac only previews files inside the folders its chat works in, or files the chat mentioned")
        }
        for file in [secret, env] {
            do { _ = try RemoteFilePreview.resolve(file.path, roots: roots); Issue.record("expected refusal") } catch let failure as RemoteFailure {
                #expect(failure.message == "the Mac does not send keys or .env files to the phone")
            }
        }
    }

    // MARK: Files a thread mentions

    private func item(_ text: String, user: Bool = false) -> ChatItem {
        ChatItem(kind: user ? .user(text) : .assistant(text))
    }

    private func refusal(_ path: String, roots: [String], mentioned: [String]) -> RemoteFailure? {
        do { _ = try RemoteFilePreview.resolve(path, roots: roots, mentioned: mentioned); return nil } catch let failure as RemoteFailure { return failure } catch { return nil }
    }

    @Test(.enabled(if: !runsOnWindows, "chat text names files by POSIX path, and the path detector does not read drive letters yet")) func aMentionedPDFOutsideTheRootsResolvesAndReadsAsPDF() throws {
        let a = try temp("a"), c = try temp("c")
        let pdf = c.appendingPathComponent("report.pdf")
        try Data("%PDF-1.4\n%%EOF".utf8).write(to: pdf)
        let mentioned = RemoteFilePreview.mentionedPaths(in: [item("The report is at \(pdf.path).")], home: "/nonexistent")
        let file = try RemoteFilePreview.resolve(pdf.path, roots: [a.path], mentioned: mentioned)
        let preview = try RemoteFilePreview.read(file)
        #expect(preview.contentType == "application/pdf")
        #expect(preview.name == "report.pdf")
    }

    @Test(.enabled(if: !runsOnWindows, "chat text names files by POSIX path, and the path detector does not read drive letters yet")) func userMessagesCountAndTildePathsExpand() throws {
        let home = try temp("home"), a = try temp("a")
        let file = home.appendingPathComponent("Docs/a.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: file, atomically: true, encoding: .utf8)
        let mentioned = RemoteFilePreview.mentionedPaths(in: [item("see ~/Docs/a.md", user: true)], home: home.path)
        #expect(try RemoteFilePreview.resolve("~/Docs/a.md", roots: [a.path], mentioned: mentioned, home: home.path) == file)
    }

    @Test func anUnmentionedFileAndAMissingOneAreRefusedTheSame() throws {
        let a = try temp("a"), c = try temp("c")
        let real = c.appendingPathComponent("real.pdf"), missing = c.appendingPathComponent("missing.pdf")
        try Data("%PDF".utf8).write(to: real)
        let first = refusal(real.path, roots: [a.path], mentioned: []), second = refusal(missing.path, roots: [a.path], mentioned: [])
        #expect(first?.status == 403)
        #expect(first?.status == second?.status)
        #expect(first?.message == second?.message)
    }

    @Test func aMentionedFolderOpensNothingBelowIt() throws {
        let a = try temp("a"), c = try temp("c")
        let file = c.appendingPathComponent("inside.md")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        #expect(refusal(file.path, roots: [a.path], mentioned: [c.path])?.status == 403)
    }

    @Test func dotDotAndSymlinksAreResolvedBeforeTheMentionMatches() throws {
        let a = try temp("a"), c = try temp("c"), d = try temp("d")
        let secretTarget = d.appendingPathComponent("other.md")
        try "x".write(to: secretTarget, atomically: true, encoding: .utf8)
        try "x".write(to: c.appendingPathComponent("ok.md"), atomically: true, encoding: .utf8)
        let link = c.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secretTarget)
        // `..` cannot hop from the mentioned file to another one.
        #expect(refusal(c.path + "/ok.md/../../" + d.lastPathComponent + "/other.md", roots: [a.path], mentioned: [c.path + "/ok.md"])?.status == 403)
        // A mentioned link is the file it points to, so only that file opens.
        #expect(refusal(secretTarget.path, roots: [a.path], mentioned: [link.path]) == nil)
        #expect(refusal(d.path + "/missing.md", roots: [a.path], mentioned: [link.path])?.status == 403)
    }

    @Test func mentionedSecretsStayRefused() throws {
        let a = try temp("a"), c = try temp("c")
        let ssh = c.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        let paths = [c.appendingPathComponent(".env"), c.appendingPathComponent("server.key"), ssh.appendingPathComponent("config")]
        for file in paths {
            try "x".write(to: file, atomically: true, encoding: .utf8)
            let failure = refusal(file.path, roots: [a.path], mentioned: [file.path])
            #expect(failure?.status == 403)
            #expect(failure?.message == "the Mac does not send keys or .env files to the phone")
        }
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
