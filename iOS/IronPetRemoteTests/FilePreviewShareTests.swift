import Foundation
import Testing
@testable import IronPetRemote

@Suite struct FilePreviewShareTests {
    @Test func theSharedItemIsAFileUnderItsOriginalName() throws {
        let data = Data("# Title".utf8)
        let url = try PreviewShareFile.write(name: "notes.md", data: data)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(url.isFileURL)
        #expect(url.lastPathComponent == "notes.md")
        #expect(try Data(contentsOf: url) == data)
    }

    @Test func aNameWithAFolderKeepsOnlyItsLastComponent() throws {
        let url = try PreviewShareFile.write(name: "/a/b/report.pdf", data: Data([1]))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(url.lastPathComponent == "report.pdf")
    }
}
