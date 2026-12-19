import XCTest
@testable import IronPetCore

/// A request the server refuses for the size of a picture goes again one step smaller, and the main picture is never dropped (part AZ, S594).
@MainActor
final class DesktopPictureFallbackAgentTests: XCTestCase {
    /// Fails the first requests with the given errors, then finishes the task.
    private final class RefusingProvider: DesktopModelProvider, @unchecked Sendable {
        var name = "Refusing model"
        var imageLimit: DesktopImageLimit
        var errors: [String]
        private(set) var screens: [DesktopScreenBlock] = []

        init(limit: DesktopImageLimit, errors: [String]) {
            imageLimit = limit
            self.errors = errors
        }

        func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            screens.append(screen)
            if !errors.isEmpty { throw DesktopProviderError(errors.removeFirst()) }
            var call = DesktopToolCall(name: "done", args: ["summary": "Finished."])
            call.id = "done-1"
            _ = await run(call)
            return DesktopTurn(text: "", calls: [call], stopReason: "end_turn", headers: 0.01, firstCall: 0.02, total: 0.03)
        }
    }

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var logged: [String] = []

    private func picture(_ byte: UInt8) -> DesktopPicture { DesktopPicture(data: Data([byte]), mediaType: "image/jpeg", width: 100, height: 100) }

    private func setUp(provider: RefusingProvider, tiled: Bool) {
        screen = FakeScreen()
        screen.screenBlockHook = { [unowned self] in
            var block = DesktopScreenBlock(text: "Screen:", picture: picture(1))
            if tiled && screen.pictureLimits.last?.tiles != false { block.tiles = [picture(2), picture(3)] }
            block.region = picture(4)
            return block
        }
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in true }))
        agent.makeProvider = { provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
    }

    func testAnImageSizeRefusalOnTheHighTierGoesAgainAtTheStandardTier() async {
        let provider = RefusingProvider(limit: DesktopImageLimits.claudeHigh, errors: ["Anthropic HTTP 400: image exceeds the maximum dimensions"])
        setUp(provider: provider, tiled: false)
        let result = await agent.run(transcript: "open the calendar and add a gym event", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(provider.screens.count, 2)
        XCTAssertEqual(screen.pictureLimits.map(\.limit.name), ["claude-high", "claude-standard"])
        XCTAssertTrue(logged.contains(DesktopPictureFallback.Step.standardTier.logLine), "\(logged)")
    }

    func testARequestSizeRefusalMergesTheTilesThenDropsTheRegionAndNeverTheMainPicture() async {
        let provider = RefusingProvider(limit: DesktopImageLimits.claudeHigh, errors: ["Anthropic HTTP 413: request_too_large", "Anthropic HTTP 413: request_too_large"])
        setUp(provider: provider, tiled: true)
        let result = await agent.run(transcript: "open the calendar and add a gym event", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(provider.screens.count, 3)
        XCTAssertEqual(provider.screens[0].tiles.count, 2)
        XCTAssertNotNil(provider.screens[0].region)
        // The second request is one merged picture, still with the region.
        XCTAssertTrue(provider.screens[1].tiles.isEmpty)
        XCTAssertNotNil(provider.screens[1].picture)
        XCTAssertNotNil(provider.screens[1].region)
        // The third has no region; the main picture is still there.
        XCTAssertNil(provider.screens[2].region)
        XCTAssertNotNil(provider.screens[2].picture)
        XCTAssertEqual(screen.pictureLimits.map(\.tiles), [true, false], "the region goes without a new picture")
        XCTAssertTrue(logged.contains(DesktopPictureFallback.Step.mergeTiles.logLine))
        XCTAssertTrue(logged.contains(DesktopPictureFallback.Step.dropRegion.logLine))
    }

    func testAnErrorThatIsNotAboutAPictureEndsTheTaskWithoutAnotherTry() async {
        let provider = RefusingProvider(limit: DesktopImageLimits.claudeHigh, errors: ["Anthropic HTTP 401: invalid x-api-key"])
        setUp(provider: provider, tiled: false)
        let result = await agent.run(transcript: "open the calendar and add a gym event", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(provider.screens.count, 1)
    }
}
