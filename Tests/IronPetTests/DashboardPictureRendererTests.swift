import AppKit
import SwiftUI
import XCTest
@testable import IronPetKit
@testable import IronPetCore
@testable import IronPet

/// The Mac's off-screen renderer behind `dashboards_screenshot`.
@MainActor
final class DashboardPictureRendererTests: XCTestCase {
    private var root: URL?

    override func setUp() async throws {
        try CISkip.unlessLocal()
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-picture-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    static let fixture = """
        export default function (ctx) {
          return Column([
            Heading("Board"),
            Row([Stat({ label: "Open", value: String(ctx.data.open), tone: "warn" }), Stat({ label: "Done", value: "12" })]),
            List([{ title: "Fix the login", caption: "api", badge: "Failing" }, { title: "Ship it", caption: "web" }]),
            Chart({ kind: "bar", points: [1, 3, 2, 5], labels: ["a", "b", "c", "d"] }),
          ]);
        }
        """

    private func makeRequest(appearance: String = "dark", width: Double = 480) async throws -> (DashboardsAPI, DashboardPictureRequest) {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: try XCTUnwrap(root)), watch: false))
        let made = try api.create(CreateDashboardRequest(title: "Board", script: Self.fixture))
        try api.store.setData(made.id, ["open": 4])
        let shown = try await api.snapshotView(made.id)
        let tree = try XCTUnwrap(shown.root, shown.error ?? "no view")
        return (api, DashboardPictureRequest(id: made.id, title: "Board", root: tree, width: width, appearance: appearance))
    }

    private func luminance(_ png: Data, x: Int = 2, y: Int = 2) throws -> Double {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
    }

    // MARK: S1

    func testTheFixtureDrawsToAPNGOfTheRequestedWidth() async throws {
        let (api, request) = try await makeRequest()
        let picture = try await DashboardPictureRenderer.render(request, dashboards: api, textScale: 1)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: picture.data))
        XCTAssertEqual(rep.pixelsWide, 480 * picture.scale)
        XCTAssertEqual(rep.pixelsWide, picture.width)
        XCTAssertEqual(rep.pixelsHigh, picture.height)
        XCTAssertGreaterThan(rep.pixelsHigh, 200 * picture.scale, "the content is taller than the padding alone")
        XCTAssertEqual(picture.data.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
        // The page has more than a flat background: it drew the stats and the chart.
        var colors = Set<UInt32>()
        for y in stride(from: 0, to: rep.pixelsHigh, by: 7) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 7) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                    colors.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255))
                }
            }
        }
        XCTAssertGreaterThan(colors.count, 8)
    }

    func testAPictureLongerThanTheCapIsDrawnAtOneX() async throws {
        let (api, request) = try await makeRequest(width: 1500)
        var tall = request
        tall.height = 3000
        let picture = try await DashboardPictureRenderer.render(tall, dashboards: api, textScale: 1)
        XCTAssertEqual(picture.scale, 1)
        XCTAssertEqual(picture.width, 1500)
        XCTAssertEqual(picture.height, 3000)
    }

    // MARK: S2

    func testRenderingOpensNoWindowAndLeavesTheKeyWindowAlone() async throws {
        let (api, request) = try await makeRequest()
        let visible = NSApp.windows.filter(\.isVisible)
        let key = NSApp.keyWindow
        let front = NSWorkspace.shared.frontmostApplication
        let all = NSApp.windows.count
        _ = try await DashboardPictureRenderer.render(request, dashboards: api, textScale: 1)
        XCTAssertEqual(NSApp.windows.filter(\.isVisible), visible)
        XCTAssertTrue(NSApp.keyWindow === key)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication, front)
        XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0.styleMask == .borderless && $0.contentView is NSHostingView<AnyView> })
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThanOrEqual(NSApp.windows.count, all, "the offscreen window was kept")
    }

    // MARK: S4

    func testTheAppearanceDecidesTheTheme() async throws {
        let (api, request) = try await makeRequest(appearance: "dark")
        let dark = try await DashboardPictureRenderer.render(request, dashboards: api, textScale: 1)
        var lightRequest = request
        lightRequest.appearance = "light"
        let light = try await DashboardPictureRenderer.render(lightRequest, dashboards: api, textScale: 1)
        XCTAssertLessThan(try luminance(dark.data), 0.3)
        XCTAssertGreaterThan(try luminance(light.data), 0.7)
    }

    // MARK: maxWidth and alignSelf

    private func page(maxWidth: Double?, alignSelf: String?) -> DashboardNode {
        DashboardNode(type: "column", children: [
            DashboardNode(type: "list", children: [DashboardNode(type: "item", text: "A row that fills the width"), DashboardNode(type: "item", text: "Another")]),
            DashboardNode(type: "card", text: "Card", children: [DashboardNode(type: "text", text: "Inside")]),
        ], maxWidth: maxWidth, alignSelf: alignSelf)
    }

    /// The first and last pixel columns that differ from the background, in points.
    private func contentSpan(of root: DashboardNode, width: Double) async throws -> (left: Double, right: Double, width: Double) {
        let (api, base) = try await makeRequest(width: width)
        var request = base
        request.root = root
        let picture = try await DashboardPictureRenderer.render(request, dashboards: api, textScale: 1)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: picture.data))
        func differs(_ a: NSColor, _ b: NSColor) -> Bool {
            abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) > 0.02
        }
        let background = try XCTUnwrap(rep.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        var first = rep.pixelsWide, last = -1
        for x in 0..<rep.pixelsWide {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), differs(c, background) {
                    first = min(first, x); last = max(last, x); break
                }
            }
        }
        let scale = Double(picture.scale)
        return (Double(first) / scale, Double(last + 1) / scale, Double(rep.pixelsWide) / scale)
    }

    func testAMaxWidthColumnIsCenteredInAWideWindow() async throws {
        let span = try await contentSpan(of: page(maxWidth: 400, alignSelf: "center"), width: 1200)
        XCTAssertLessThanOrEqual(span.right - span.left, 400 + 1)
        XCTAssertEqual(span.left, span.width - span.right, accuracy: 1)
    }

    func testAMaxWidthColumnFillsANarrowWindow() async throws {
        let capped = try await contentSpan(of: page(maxWidth: 400, alignSelf: "center"), width: 300)
        let plain = try await contentSpan(of: page(maxWidth: nil, alignSelf: nil), width: 300)
        XCTAssertEqual(capped.left, plain.left, accuracy: 1)
        XCTAssertEqual(capped.right, plain.right, accuracy: 1)
    }

    func testAMaxWidthColumnWithoutAlignSelfStaysAtTheLeadingEdge() async throws {
        let span = try await contentSpan(of: page(maxWidth: 400, alignSelf: nil), width: 1200)
        let plain = try await contentSpan(of: page(maxWidth: nil, alignSelf: nil), width: 1200)
        XCTAssertEqual(span.left, plain.left, accuracy: 1)
        XCTAssertLessThanOrEqual(span.right - span.left, 400 + 1)
    }

    private func cappedChild(grow: Bool?) -> DashboardNode {
        DashboardNode(type: "column", children: [DashboardNode(type: "card", text: "Capped", children: [DashboardNode(type: "text", text: "x")])], grow: grow, maxWidth: 120)
    }

    func testARowChildWithMaxWidthIsCappedAndDoesNotFill() async throws {
        let beside = DashboardNode(type: "text", text: "beside")
        let capped = DashboardNode(type: "column", children: [DashboardNode(type: "row", children: [cappedChild(grow: nil), beside])])
        let alone = DashboardNode(type: "column", children: [DashboardNode(type: "row", children: [cappedChild(grow: nil)])])
        let withSibling = try await contentSpan(of: capped, width: 1200)
        let cappedOnly = try await contentSpan(of: alone, width: 1200)
        XCTAssertLessThanOrEqual(cappedOnly.right - cappedOnly.left, 120 + 1, "the row does not stretch the capped child")
        XCTAssertLessThan(withSibling.right, 1200 / 2, "the sibling sits next to the capped child, not far right")
    }

    func testAGrowingRowChildGrowsOnlyUpToItsMaxWidth() async throws {
        let root = DashboardNode(type: "column", children: [DashboardNode(type: "row", children: [cappedChild(grow: true)])])
        let span = try await contentSpan(of: root, width: 1200)
        XCTAssertLessThanOrEqual(span.right - span.left, 120 + 1)
        let sibling = DashboardNode(type: "column", children: [DashboardNode(type: "row", children: [cappedChild(grow: true), DashboardNode(type: "text", text: "beside", grow: false)])])
        let both = try await contentSpan(of: sibling, width: 1200)
        XCTAssertLessThan(both.right, 1200 / 2, "the capped slot does not take the leftover width")
    }

    // MARK: Evidence

    /// With IRONPET_SCREENSHOT_DIR set, writes the fixture's pictures there for a person to look at.
    func testWritesTheFixturePicturesWhenAskedTo() async throws {
        guard let dir = ProcessInfo.processInfo.environment["IRONPET_SCREENSHOT_DIR"] else { throw XCTSkip("no IRONPET_SCREENSHOT_DIR") }
        let (api, request) = try await makeRequest()
        for appearance in ["dark", "light"] {
            var r = request
            r.appearance = appearance
            let picture = try await DashboardPictureRenderer.render(r, dashboards: api, textScale: 1)
            try picture.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("dashboard-screenshot-\(appearance).png"))
        }
    }
}
