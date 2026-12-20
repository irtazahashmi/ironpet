import XCTest
@testable import IronPetCore

/// The picture sized by the model's image limit, in tiles when that is not enough (part AZ, S589 to S601).
final class DesktopImageLimitsTests: XCTestCase {
    private func display(_ width: Double, _ height: Double, x: Double = 0, y: Double = 0) -> DesktopRect {
        DesktopRect(x: x, y: y, width: width, height: height)
    }

    // MARK: S589

    func testTheReferenceRuleSizesTheDisplaysOfTheTable() {
        let high = DesktopImageLimits.claudeHigh
        // 2560 x 1440 is 4,784 tokens exactly at the high tier and is not resized.
        let qhd = DesktopImageLimits.plan(display: display(2560, 1440), limit: high)
        XCTAssertEqual(qhd.width, 2560)
        XCTAssertEqual(qhd.height, 1440)
        XCTAssertEqual(high.tokens(width: qhd.width, height: qhd.height), 4_784)
        XCTAssertFalse(qhd.isTiled)
        // A laptop display is never made larger than it is in points.
        let laptop = DesktopImageLimits.plan(display: display(1512, 982), limit: high)
        XCTAssertEqual(laptop.width, 1512)
        XCTAssertEqual(laptop.height, 982)
        XCTAssertEqual(laptop.pointsPerPixel, 1.0, accuracy: 0.001)
        // His display 2: 2576 x 1078 at 1.34 points per pixel, one picture, 3,588 tokens.
        let wide = DesktopImageLimits.plan(display: display(3440, 1440), limit: high)
        XCTAssertEqual(wide.width, 2576)
        XCTAssertEqual(wide.height, 1078)
        XCTAssertEqual(wide.pointsPerPixel, 1.335, accuracy: 0.005)
        XCTAssertEqual(high.tokens(width: wide.width, height: wide.height), 3_588)
        XCTAssertFalse(wide.isTiled)
        let superWide = DesktopImageLimits.plan(display: display(5120, 1440), limit: high)
        XCTAssertEqual(superWide.width, 2576)
        XCTAssertEqual(superWide.height, 724)
        XCTAssertFalse(superWide.isTiled)
        XCTAssertLessThan(superWide.pointsPerPixel, 2.0)
    }

    func testTheStandardTierAndTheChatGPTPlanHaveTheirOwnSizes() {
        let standard = DesktopImageLimits.claudeStandard
        // 2560 x 1440 does not fit 1,568 patches at 1,568 px, so the long edge comes down until it does.
        let qhdStandard = DesktopImageLimits.plan(display: display(2560, 1440), limit: standard)
        XCTAssertLessThan(qhdStandard.width, 1568)
        XCTAssertLessThanOrEqual(standard.patches(width: qhdStandard.width, height: qhdStandard.height), standard.maxPatches)
        XCTAssertFalse(qhdStandard.isTiled)
        // His display 2 is 2.19 points per pixel at the standard tier, so it is two tiles there and one picture on Claude 4.7 and later.
        XCTAssertEqual(DesktopImageLimits.plan(display: display(3440, 1440), limit: standard).tiles.count, 2)
        let plan = DesktopImageLimits.chatGPTPlan
        let wide = DesktopImageLimits.plan(display: display(3440, 1440), limit: plan)
        XCTAssertEqual(wide.width, 2048)
        XCTAssertEqual(wide.height, 857)
        XCTAssertLessThanOrEqual(plan.patches(width: wide.width, height: wide.height), plan.maxPatches)
        let qhd = DesktopImageLimits.plan(display: display(2560, 1440), limit: plan)
        XCTAssertLessThanOrEqual(plan.patches(width: qhd.width, height: qhd.height), plan.maxPatches)
        XCTAssertLessThanOrEqual(max(qhd.width, qhd.height), plan.maxLongEdge)
    }

    func testNoPictureGoesOverItsEntryAtAnySize() {
        for limit in [DesktopImageLimits.claudeHigh, DesktopImageLimits.claudeStandard, DesktopImageLimits.openAI, DesktopImageLimits.chatGPTPlan] {
            for size in [(640.0, 480.0), (1440.0, 900.0), (3440.0, 1440.0), (5120.0, 1440.0), (6016.0, 3384.0), (1440.0, 5120.0), (7680.0, 4320.0)] {
                let plan = DesktopImageLimits.plan(display: display(size.0, size.1), limit: limit)
                if plan.isTiled {
                    for tile in plan.tiles { XCTAssertTrue(limit.accepts(width: tile.width, height: tile.height), "\(limit.name) \(size) tile \(tile)") }
                } else {
                    XCTAssertTrue(limit.accepts(width: plan.width, height: plan.height), "\(limit.name) \(size)")
                }
            }
        }
    }

    func testTheModelIdPicksTheTier() {
        XCTAssertEqual(DesktopImageLimits.anthropic(model: "claude-sonnet-5-5"), DesktopImageLimits.claudeHigh)
        XCTAssertEqual(DesktopImageLimits.anthropic(model: "claude-opus-4-7"), DesktopImageLimits.claudeHigh)
        XCTAssertEqual(DesktopImageLimits.anthropic(model: "claude-fable-5-2"), DesktopImageLimits.claudeHigh)
        XCTAssertEqual(DesktopImageLimits.anthropic(model: "claude-haiku-4-5"), DesktopImageLimits.claudeStandard)
        XCTAssertEqual(DesktopImageLimits.anthropic(model: "claude-sonnet-4-6"), DesktopImageLimits.claudeStandard)
        XCTAssertEqual(DesktopImageLimits.anthropic(model: "something-else"), DesktopImageLimits.claudeStandard)
    }

    // MARK: S590

    func testAVeryWideDisplayIsTwoTilesSideBySideWithAnOverlap() {
        let plan = DesktopImageLimits.plan(display: display(6016, 3384), limit: DesktopImageLimits.claudeHigh)
        XCTAssertEqual(plan.tiles.count, 2)
        XCTAssertLessThan(plan.pointsPerPixel, 2.0)
        let first = plan.tiles[0], second = plan.tiles[1]
        XCTAssertEqual(first.x, 0)
        XCTAssertEqual(second.x + second.width, plan.width)
        XCTAssertGreaterThanOrEqual(first.x + first.width - second.x, DesktopImageLimits.overlap)
        XCTAssertEqual(first.height, plan.height)
        XCTAssertEqual(second.y, 0)
    }

    func testTheChatGPTPlanCapGivesTwoTilesForAnUltraWideDisplay() {
        let plan = DesktopImageLimits.plan(display: display(5120, 1440), limit: DesktopImageLimits.chatGPTPlan)
        XCTAssertEqual(plan.tiles.count, 2)
        XCTAssertGreaterThanOrEqual(plan.tiles[0].x + plan.tiles[0].width - plan.tiles[1].x, DesktopImageLimits.overlap)
    }

    func testATallDisplayIsCutTopAndBottom() {
        let plan = DesktopImageLimits.plan(display: display(1440, 5120), limit: DesktopImageLimits.chatGPTPlan)
        XCTAssertEqual(plan.tiles.count, 2)
        XCTAssertEqual(plan.tiles[0].y, 0)
        XCTAssertEqual(plan.tiles[0].x, 0)
        XCTAssertEqual(plan.tiles[0].width, plan.width)
        XCTAssertEqual(plan.tiles[1].y + plan.tiles[1].height, plan.height)
        XCTAssertGreaterThanOrEqual(plan.tiles[0].y + plan.tiles[0].height - plan.tiles[1].y, DesktopImageLimits.overlap)
    }

    func testMoreThanThreeTilesAreCappedAtThreeAndSaid() {
        let plan = DesktopImageLimits.plan(display: display(30_000, 2_000), limit: DesktopImageLimits.claudeStandard)
        XCTAssertEqual(plan.tiles.count, 3)
        XCTAssertTrue(plan.capped)
    }

    func testTilesOffKeepsOnePictureAtTheCap() {
        let plan = DesktopImageLimits.plan(display: display(6016, 3384), limit: DesktopImageLimits.claudeHigh, tiles: false)
        XCTAssertTrue(plan.tiles.isEmpty)
        XCTAssertLessThanOrEqual(max(plan.width, plan.height), DesktopImageLimits.claudeHigh.maxLongEdge)
        XCTAssertTrue(DesktopImageLimits.claudeHigh.accepts(width: plan.width, height: plan.height))
    }

    // MARK: S591

    private func map(_ frame: DesktopRect, plan: DesktopImageLimit) -> (DesktopPictureMap, DesktopPicturePlan) {
        let made = DesktopImageLimits.plan(display: frame, limit: plan)
        return (DesktopPictureMap(display: frame, width: made.width, height: made.height, plan: made), made)
    }

    func testTheMapRoundTripsOnADisplayAtANegativeOriginForSingleAndTiledPictures() {
        let frames = [display(3440, 1440, x: -3440, y: 0), display(6016, 3384, x: -3440, y: 0)]
        for frame in frames {
            let (map, plan) = map(frame, plan: DesktopImageLimits.claudeHigh)
            for pixel in [(0.0, 0.0), (Double(plan.width) / 2, Double(plan.height) / 2), (Double(plan.width), Double(plan.height)), (1000, 700)] {
                guard let point = map.point(x: pixel.0, y: pixel.1) else { return XCTFail("no point for \(pixel)") }
                let back = map.pixel(of: point)
                XCTAssertEqual(Double(back?.x ?? -1), pixel.0, accuracy: 1)
                XCTAssertEqual(Double(back?.y ?? -1), pixel.1, accuracy: 1)
            }
            // The origin pixel is the display's corner, not 0,0.
            XCTAssertEqual(map.point(x: 0, y: 0), DesktopPoint(x: -3440, y: 0))
        }
    }

    func testAPixelInTheOverlapIsTheSamePointInBothTiles() {
        let (map, plan) = map(display(6016, 3384), plan: DesktopImageLimits.claudeHigh)
        let first = plan.tiles[0], second = plan.tiles[1]
        let seam = Double(second.x) + Double(DesktopImageLimits.overlap) / 2
        XCTAssertLessThan(seam, Double(first.x + first.width))
        // Pixels are those of the whole picture, so the one pixel names one point whichever tile the model read it in.
        let point = map.point(x: seam, y: 100)
        XCTAssertNotNil(point)
        XCTAssertEqual(map.pixel(of: point!)?.x, Int(seam.rounded()))
    }

    // MARK: S592

    func testTheTileLineCarriesTheNumbersInTilesModeOnly() {
        let wide = DesktopImageLimits.plan(display: display(6016, 3384), limit: DesktopImageLimits.claudeHigh)
        let facts = DesktopPictureFacts(display: display(6016, 3384), plan: wide)
        let line = facts.tileLine ?? ""
        XCTAssertTrue(line.hasPrefix("The screen is sent as 2 tiles of one \(wide.width) × \(wide.height) picture: tile 1 is x 0 to \(wide.tiles[0].width), tile 2 is x \(wide.tiles[1].x) to \(wide.width) (64 pixels overlap). Use pixels of the whole picture."), line)
        let single = DesktopPictureFacts(display: display(3440, 1440), plan: DesktopImageLimits.plan(display: display(3440, 1440), limit: DesktopImageLimits.claudeHigh))
        XCTAssertNil(single.tileLine)
    }

    // MARK: S595

    func testOnlyTheTableHoldsALongEdgeForTheAgentsPictures() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let desktop = root.appendingPathComponent("Sources/IronPetCore/Desktop")
        let files = FileManager.default.enumerator(at: desktop, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty)
        for file in files where file.lastPathComponent != "DesktopImageLimits.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("static let longEdge = 1280"), file.lastPathComponent)
            XCTAssertFalse(text.contains("2_576") || text.contains("2576"), "\(file.lastPathComponent) holds the Claude edge")
            XCTAssertFalse(text.contains("1_568") || text.contains("1568"), "\(file.lastPathComponent) holds the standard edge")
        }
    }

    // MARK: S598

    func testTheFactsAndTheLogLineForSingleAndTilesMode() throws {
        let one = DesktopPictureFacts(display: display(3440, 1440), plan: DesktopImageLimits.plan(display: display(3440, 1440), limit: DesktopImageLimits.claudeHigh))
        XCTAssertEqual(one.mode, "single")
        XCTAssertEqual(one.logLine, "Picture 2576×1078 of 3440×1440 points, 1.34 points per pixel, single")
        XCTAssertEqual(one.limit, "claude-high")
        XCTAssertTrue(one.tiles.isEmpty)
        let plan = DesktopImageLimits.plan(display: display(6016, 3384), limit: DesktopImageLimits.claudeHigh)
        let tiled = DesktopPictureFacts(display: display(6016, 3384), plan: plan)
        XCTAssertEqual(tiled.mode, "tiles")
        XCTAssertEqual(tiled.tiles.count, 2)
        XCTAssertTrue(tiled.logLine.hasPrefix("Picture 2 tiles of \(plan.width)×\(plan.height) for 6016×3384 points, "), tiled.logLine)
        let data = try JSONEncoder().encode(tiled)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["mode", "displayWidth", "displayHeight", "width", "height", "pointsPerPixel", "limit", "tiles"] { XCTAssertNotNil(json[key], key) }
    }

    // MARK: S601

    func testTheEstimateCountsTilesAndTheRegionWithTheProvidersPatchRule() {
        let limit = DesktopImageLimits.claudeHigh
        let tile = DesktopPicture(data: Data([1]), mediaType: "image/jpeg", width: 1_800, height: 2_000)
        let region = DesktopPicture(data: Data([2]), mediaType: "image/jpeg", width: 800, height: 600)
        var block = DesktopScreenBlock(text: "", picture: DesktopPicture(data: Data([3]), mediaType: "image/jpeg", width: 3_000, height: 2_000))
        block.tiles = [tile, tile]
        block.region = region
        let expected = 2 * limit.tokens(width: 1_800, height: 2_000) + limit.tokens(width: 800, height: 600)
        XCTAssertEqual(DesktopCompaction.screenEstimate(block, limit: limit), expected)
        // The OpenAI rule counts 32 px patches at 1.2 tokens.
        let openAI = DesktopImageLimits.openAI
        XCTAssertEqual(DesktopCompaction.screenEstimate(block, limit: openAI), 2 * openAI.tokens(width: 1_800, height: 2_000) + openAI.tokens(width: 800, height: 600))
        XCTAssertNotEqual(expected, DesktopCompaction.screenEstimate(block, limit: openAI))
    }

    // MARK: S596, S597

    func testTheTilesCoverTheWholePictureAndAChangeInTheOverlapIsInBoth() {
        for frame in [display(6016, 3384), display(1440, 9000), display(12_000, 2_000)] {
            let plan = DesktopImageLimits.plan(display: frame, limit: DesktopImageLimits.claudeHigh)
            XCTAssertGreaterThan(plan.tiles.count, 1)
            let horizontal = plan.tiles[0].width < plan.width
            // Every pixel of the whole picture is in some tile, so a check on the whole picture sees what the model sees.
            let end = horizontal ? plan.width : plan.height
            var covered = 0
            for tile in plan.tiles {
                let start = horizontal ? tile.x : tile.y
                XCTAssertLessThanOrEqual(start, covered, "a gap before \(tile)")
                covered = max(covered, start + (horizontal ? tile.width : tile.height))
            }
            XCTAssertEqual(covered, end)
            // The middle of the overlap is in both neighbours: a rect painted there shows in each.
            for pair in zip(plan.tiles, plan.tiles.dropFirst()) {
                let seam = horizontal ? pair.1.x + DesktopImageLimits.overlap / 2 : pair.1.y + DesktopImageLimits.overlap / 2
                let firstEnd = horizontal ? pair.0.x + pair.0.width : pair.0.y + pair.0.height
                XCTAssertLessThan(seam, firstEnd)
            }
        }
    }

    func testTheDragCheckOnTwoCropsOfDifferentSizesCannotCompareAndSaysNoEffectNever() {
        let box = DesktopRect(x: 0, y: 0, width: 100, height: 100)
        let before = DesktopCrop(rect: box, width: 100, height: 100, grey: 10, capturedAt: Date())
        let after = DesktopCrop(rect: box, width: 120, height: 100, grey: 10, capturedAt: Date())
        XCTAssertNil(DesktopDragCheck.measure(before: before, after: after, box: box, masked: [], covered: [], fresh: true))
    }

    // MARK: S594

    func testAnImageSizeRefusalStepsDownToTheStandardTierThenMergesThenDropsTheRegion() {
        let image = DesktopProviderError("Anthropic HTTP 400: messages.0.content.3.image: image exceeds the maximum dimensions allowed")
        XCTAssertEqual(DesktopPictureFallback.refusal(image), .imageSize)
        let request = DesktopProviderError("Anthropic HTTP 413: request_too_large")
        XCTAssertEqual(DesktopPictureFallback.refusal(request), .requestSize)
        XCTAssertNil(DesktopPictureFallback.refusal(DesktopProviderError("Anthropic HTTP 401: invalid x-api-key")))
        XCTAssertNil(DesktopPictureFallback.refusal(DesktopProviderError("Anthropic HTTP 429: rate limit exceeded")))
        // An image-size refusal on the high tier steps down to the standard tier first.
        XCTAssertEqual(DesktopPictureFallback.step(after: .imageSize, limit: DesktopImageLimits.claudeHigh, tiled: true, hasRegion: true), .standardTier)
        // A request-size refusal merges the tiles first, then drops the region.
        XCTAssertEqual(DesktopPictureFallback.step(after: .requestSize, limit: DesktopImageLimits.claudeHigh, tiled: true, hasRegion: true), .mergeTiles)
        XCTAssertEqual(DesktopPictureFallback.step(after: .requestSize, limit: DesktopImageLimits.claudeHigh, tiled: false, hasRegion: true), .dropRegion)
        // Nothing is left to give up: the main picture is never dropped.
        XCTAssertNil(DesktopPictureFallback.step(after: .requestSize, limit: DesktopImageLimits.claudeHigh, tiled: false, hasRegion: false))
        // The standard tier has no lower step for an image refusal; the tiles and the region still go.
        XCTAssertEqual(DesktopPictureFallback.step(after: .imageSize, limit: DesktopImageLimits.claudeStandard, tiled: true, hasRegion: false), .mergeTiles)
    }
}
