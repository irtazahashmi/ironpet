import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `Image` and `Progress`: an image address loads only from an approved host, a local file stays inside the dashboard's folder, and
/// a progress value stays between 0 and 1.
final class DashboardImageProgressTests: XCTestCase {
    private func root(_ script: String, allowed: Set<String> = []) async throws -> DashboardNode {
        try await DashboardRuntime.render(script: script, data: [:], allowed: allowed, host: DashboardRuntime.Host()).root
    }

    private func first(_ script: String, allowed: Set<String> = []) async throws -> DashboardNode {
        let tree = try await root(script, allowed: allowed)
        return try XCTUnwrap(tree.children?.first)
    }

    private func image(_ props: String, allowed: Set<String> = []) async throws -> DashboardNode {
        try await first("export default { view() { return Column([Image(\(props))]); } };", allowed: allowed)
    }

    private func progress(_ props: String) async throws -> DashboardNode {
        try await first("export default { view() { return Column([Progress(\(props))]); } };")
    }

    // S1
    func testAnImageFromAnApprovedHostKeepsItsAddress() async throws {
        let node = try await image(#"{ url: "https://api.github.com/users/octocat/avatar.png", alt: "Octocat" }"#, allowed: ["network:api.github.com"])
        XCTAssertEqual(node.type, "image")
        XCTAssertEqual(node.url, "https://api.github.com/users/octocat/avatar.png")
        XCTAssertEqual(node.text, "Octocat")
    }

    func testTheHostIsComparedWithoutCaseAndWithAPort() async throws {
        let node = try await image(#"{ url: "https://API.GitHub.com:8443/a.png", alt: "x" }"#, allowed: ["network:api.github.com"])
        XCTAssertNotNil(node.url)
    }

    // S2
    func testAnImageFromAHostThatIsNotApprovedHasOnlyTheAltText() async throws {
        let node = try await image(#"{ url: "https://evil.example/a.png", alt: "Chart" }"#, allowed: ["network:api.github.com"])
        XCTAssertNil(node.url)
        XCTAssertNil(node.path)
        XCTAssertEqual(node.text, "Chart")
    }

    func testAnImageWithNoApprovedHostAtAllHasOnlyTheAltText() async throws {
        let node = try await image(#"{ url: "https://api.github.com/a.png", alt: "Chart" }"#)
        XCTAssertNil(node.url)
    }

    func testAnAddressThatHidesAnotherHostIsRefused() async throws {
        for url in ["https://api.github.com@evil.example/a.png", "https://api.github.com.evil.example/a.png", "https://api.github.com\\@evil.example/a.png",
                    "http://api.github.com:80@evil.example/", "ftp://api.github.com/a.png", "//api.github.com/a.png", "https://evil.example#@api.github.com"] {
            let literal = DashboardRuntime.jsonStringLiteral(url)
            let node = try await image("{ url: \(literal), alt: \"x\" }", allowed: ["network:api.github.com"])
            XCTAssertNil(node.url, url)
        }
    }

    func testAnImageDoesNotCallFetch() async throws {
        let calls = Counter()
        let host = DashboardRuntime.Host(fetch: { _, _, _, _, _ in calls.count += 1; return DashboardRuntime.FetchResult(status: 200) })
        let script = #"export default { view() { return Column([Image({ url: "https://evil.example/a.png", alt: "x" })]); } };"#
        _ = try await DashboardRuntime.render(script: script, data: [:], allowed: ["network:api.github.com"], host: host)
        XCTAssertEqual(calls.count, 0)
    }

    func testAPathInsideTheFolderIsKeptAndOtherPathsAreDropped() async throws {
        let kept = try await image(#"{ path: "assets/logo.png", alt: "Logo" }"#)
        XCTAssertEqual(kept.path, "assets/logo.png")
        for path in ["/etc/hosts", "~/Pictures/a.png", "../a.png", "assets/../../a.png", "a\\\\b.png", ""] {
            let node = try await image("{ path: \(DashboardRuntime.jsonStringLiteral(path)), alt: \"x\" }")
            XCTAssertNil(node.path, path)
            XCTAssertEqual(node.text, "x")
        }
    }

    func testAnImageWithNothingToShowStillHasItsAltText() async throws {
        let node = try await image(#"{ alt: "Nothing" }"#)
        XCTAssertEqual(node.type, "image")
        XCTAssertEqual(node.text, "Nothing")
    }

    /// A class dashboard through the API, with the host approved the way a person approves it.
    @MainActor
    func testAClassDashboardDrawsImagesAndProgressThroughTheApproval() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-image-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: folder), watch: false))
        api.stepDeadline = 2
        let script = """
        export default class extends Dashboard {
          init(ctx, cx) { this.done = 0.25; }
          render() {
            return Column([Image({ url: "https://api.github.com/a.png", alt: "a" }), Image({ url: "https://evil.example/b.png", alt: "b" }), Progress({ value: this.done })]);
          }
        }
        """
        let made = try api.create(CreateDashboardRequest(title: "Pics", capabilities: DashboardCapabilities(network: ["api.github.com"]), script: script))
        let before = try await api.view(made.id)
        XCTAssertNil(before.root?.children?.first?.url, "nothing is approved yet")
        try api.approve(made.id)
        let after = try await api.view(made.id)
        let kids = try XCTUnwrap(after.root?.children)
        XCTAssertEqual(kids.map(\.type), ["image", "image", "progress"])
        XCTAssertEqual(kids[0].url, "https://api.github.com/a.png")
        XCTAssertNil(kids[1].url)
        XCTAssertEqual(kids[1].text, "b")
        XCTAssertEqual(kids[2].fraction, 0.25)
        api.close(made.id)
    }

    // S3
    func testAProgressWithAValueIsFilledToIt() async throws {
        let node = try await progress("{ value: 0.4 }")
        XCTAssertEqual(node.type, "progress")
        XCTAssertEqual(node.fraction, 0.4)
    }

    func testAProgressWithNoValueIsIndeterminate() async throws {
        for props in ["{}", "", "{ value: null }", "{ value: undefined }", "{ value: 'soon' }", "{ value: NaN }"] {
            let node = try await progress(props)
            XCTAssertEqual(node.type, "progress", props)
            XCTAssertNil(node.fraction, props)
        }
    }

    func testAProgressValueStaysBetweenZeroAndOne() async throws {
        let low = try await progress("{ value: -2 }")
        let high = try await progress("{ value: 7 }")
        XCTAssertEqual(low.fraction, 0)
        XCTAssertEqual(high.fraction, 1)
    }

    func testAProgressKeepsItsLabelAndTone() async throws {
        let node = try await progress(#"{ value: 0.5, label: "Upload", tone: "good" }"#)
        XCTAssertEqual(node.text, "Upload")
        XCTAssertEqual(node.tone, "good")
    }

    func testTheNodesSurviveTheWire() throws {
        let tree = DashboardNode(type: "column", children: [DashboardNode(type: "image", text: "x", url: "https://api.github.com/a.png", path: nil),
                                                            DashboardNode(type: "progress", fraction: 0.4)])
        let again = try JSONDecoder().decode(DashboardNode.self, from: JSONEncoder().encode(tree))
        XCTAssertEqual(again, tree)
    }

    // MARK: Local files

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-images-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("assets"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testALocalImageInsideTheFolderResolves() throws {
        let dashboard = try folder()
        let file = dashboard.appendingPathComponent("assets/logo.png")
        try Data([1, 2, 3]).write(to: file)
        XCTAssertEqual(DashboardImages.resolve("assets/logo.png", in: dashboard)?.lastPathComponent, "logo.png")
    }

    func testALocalPathOutsideTheFolderDoesNotResolve() throws {
        let dashboard = try folder()
        let outside = dashboard.deletingLastPathComponent().appendingPathComponent("ironpet-outside-\(UUID().uuidString).png")
        try Data([1]).write(to: outside)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        XCTAssertNil(DashboardImages.resolve("../" + outside.lastPathComponent, in: dashboard))
        XCTAssertNil(DashboardImages.resolve(outside.path, in: dashboard))
        // A link inside the folder that points outside it is refused too.
        try FileManager.default.createSymbolicLink(at: dashboard.appendingPathComponent("link.png"), withDestinationURL: outside)
        XCTAssertNil(DashboardImages.resolve("link.png", in: dashboard))
    }

    func testALocalFileThatIsNotAnImageDoesNotResolve() throws {
        let dashboard = try folder()
        try Data("{}".utf8).write(to: dashboard.appendingPathComponent("storage.json"))
        XCTAssertNil(DashboardImages.resolve("storage.json", in: dashboard))
        XCTAssertNil(DashboardImages.resolve("assets/missing.png", in: dashboard))
        XCTAssertNil(DashboardImages.resolve("assets", in: dashboard))
    }
}

private final class Counter: @unchecked Sendable { var count = 0 }
