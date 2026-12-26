import XCTest

/// Text a person or an agent reads must use the pet's own name, not the default "Ghost". The scan reads the source files and fails
/// on a line that holds the word "Ghost" outside a comment, unless the line is on the allow list below.
final class PetNameTextTests: XCTestCase {
    /// Directories under the repository root that the scan reads.
    static let roots = ["Sources", "iOS"]

    /// Files that hold sample data for previews, which names the sample pet on purpose.
    static let excludedFiles = ["PreviewRenderer.swift", "PreviewVideos.swift"]

    /// Path fragments the scan skips: the iOS tests and UI tests, and the demo mode, whose pet is Ghost.
    static let excludedPaths = ["iOS/IronPetRemoteTests/", "iOS/IronPetRemoteUITests/", "iOS/IronPetRemote/Demo/"]

    struct Allowed {
        var fileSuffix: String
        var lineContains: String
        var reason: String
    }

    /// Lines that name the bundled Ghost pet or compare against its stored name. The entry names the file as well as the line, so it
    /// stops matching when the line moves to another file.
    static let allowed: [Allowed] = [
        Allowed(fileSuffix: "IronPetCore/Support/Config.swift", lineContains: "name: String = \"Ghost\"", reason: "default name of the bundled pet"),
        Allowed(fileSuffix: "IronPetCore/Support/Config.swift", lineContains: "var name = \"Ghost\"", reason: "default name of the bundled pet"),
        Allowed(fileSuffix: "IronPetCore/Agents/AgentMCP.swift", lineContains: "Leave out for the bundled Ghost", reason: "names the bundled sprite sheet"),
        Allowed(fileSuffix: "IronPetCore/Agents/AgentRegistry.swift", lineContains: "'Ghost'", reason: "seed row of the agent table, persisted data"),
        Allowed(fileSuffix: "IronPetCore/Sync/SyncLog.swift", lineContains: "name != \"Ghost\"", reason: "migration 642 compares against the stored name"),
        Allowed(fileSuffix: "IronPetCore/Pet/PetLibrary.swift", lineContains: "previous = \"Ghost\"", reason: "the bundled pet is stored under this name"),
        Allowed(fileSuffix: "IronPetCore/Desktop/Agent/DesktopEndNotice.swift", lineContains: ".handedOver(\"Ghost\")", reason: "sample outcome used by previews"),
        Allowed(fileSuffix: "IronPetKit/PhaseFourModels.swift", lineContains: "public init(name: String = \"Ghost\"", reason: "default name of RemoteConfig.Pet, the bundled pet"),
        Allowed(fileSuffix: "IronPetKit/PhoneAgent/PhoneAgentSkills.swift", lineContains: "name: String = \"Ghost\"", reason: "default name of the bundled pet, tests call it without a name"),
        Allowed(fileSuffix: "IronPetKit/Standalone/SyncedPet.swift", lineContains: "name: \"Ghost\"", reason: "the bundled pet"),
        Allowed(fileSuffix: "IronPetRemote/PhoneAgent/StandaloneAgentModel.swift", lineContains: "?? \"Ghost\"", reason: "a legacy pet saved with an empty name is the bundled Ghost"),
    ]

    struct Hit: CustomStringConvertible {
        var file: String
        var line: Int
        var text: String
        var description: String { "\(file):\(line): \(text)" }
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The code of a Swift line without its trailing `//` comment. A `//` inside a string literal stays.
    static func code(of line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("//") { return "" }
        var search = line.startIndex
        while let range = line.range(of: " // ", range: search..<line.endIndex) {
            let before = line[line.startIndex..<range.lowerBound]
            if before.filter({ $0 == "\"" }).count % 2 == 0 { return String(before) }
            search = range.upperBound
        }
        return line
    }

    /// Every line of `text` that names Ghost outside a comment.
    static func hits(in text: String, file: String, isMarkdown: Bool = false) -> [Hit] {
        var found: [Hit] = []
        for (offset, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = isMarkdown ? String(raw) : code(of: String(raw))
            guard line.range(of: #"\bGhost\b"#, options: .regularExpression) != nil else { continue }
            if allowed.contains(where: { file.hasSuffix($0.fileSuffix) && line.contains($0.lineContains) }) { continue }
            found.append(Hit(file: file, line: offset + 1, text: line.trimmingCharacters(in: .whitespaces)))
        }
        return found
    }

    private static func files(under root: String, matching keep: (URL) -> Bool) -> [URL] {
        let dir = repoRoot.appendingPathComponent(root)
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }.filter(keep).sorted { $0.path < $1.path }
    }

    private static func relative(_ url: URL) -> String {
        String(url.path.dropFirst(repoRoot.path.count + 1))
    }

    func testNoFixedPetNameInText() {
        var hits: [Hit] = []
        for root in Self.roots {
            for url in Self.files(under: root, matching: { $0.pathExtension == "swift" && !Self.excludedFiles.contains($0.lastPathComponent) && !Self.excludedPaths.contains(where: Self.relative($0).contains) }) {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                hits += Self.hits(in: text, file: Self.relative(url))
            }
        }
        for url in Self.files(under: "skills", matching: { $0.lastPathComponent == "SKILL.md" }) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            hits += Self.hits(in: text, file: Self.relative(url), isMarkdown: true)
        }
        XCTAssertTrue(hits.isEmpty, "Text must use the pet's name from the config, not \"Ghost\". Use ConfigStore.shared.config.pet.name, or add the line to PetNameTextTests.allowed with a reason:\n" + hits.map(\.description).joined(separator: "\n"))
    }

    func testDetectsAFixedNameButNotComments() {
        XCTAssertEqual(Self.hits(in: "let a = \"Ask Ghost\"", file: "a.swift").count, 1)
        XCTAssertTrue(Self.hits(in: "// Ask Ghost", file: "a.swift").isEmpty)
        XCTAssertTrue(Self.hits(in: "/// Ask Ghost", file: "a.swift").isEmpty)
        XCTAssertTrue(Self.hits(in: "let a = 1 // Ghost", file: "a.swift").isEmpty)
        XCTAssertEqual(Self.hits(in: "let a = \"http://x // Ghost\"", file: "a.swift").count, 1)
        XCTAssertTrue(Self.hits(in: "let a = \"Ghosts\"", file: "a.swift").isEmpty)
    }
}
