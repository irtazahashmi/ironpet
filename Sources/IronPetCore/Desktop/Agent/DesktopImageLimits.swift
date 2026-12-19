import Foundation

/// What one model accepts as an image, and the size and tiles of the helper's picture that follow from it. This is the only file
/// with image limits for the agent's pictures.
package struct DesktopImageLimit: Equatable, Sendable {
    /// The name the frame JSON and the Helper log give this entry.
    package var name: String
    package var maxLongEdge: Int
    /// The most patches one picture may have.
    package var maxPatches: Int
    /// The side of a patch in pixels.
    package var patch: Int
    package var tokensPerPatch: Double

    package init(name: String, maxLongEdge: Int, maxPatches: Int, patch: Int, tokensPerPatch: Double) {
        self.name = name
        self.maxLongEdge = maxLongEdge
        self.maxPatches = maxPatches
        self.patch = patch
        self.tokensPerPatch = tokensPerPatch
    }

    /// The patches of a picture, each side rounded up.
    package func patches(width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return 0 }
        return ((width + patch - 1) / patch) * ((height + patch - 1) / patch)
    }

    /// The input tokens of one picture of this size.
    package func tokens(width: Int, height: Int) -> Int {
        Int((Double(patches(width: width, height: height)) * tokensPerPatch).rounded(.up))
    }

    /// Whether a picture of this size is within the entry.
    package func accepts(width: Int, height: Int) -> Bool {
        max(width, height) <= maxLongEdge && patches(width: width, height: height) <= maxPatches
    }
}

package enum DesktopImageLimits {
    // Sources, read on 2026-12-19.
    // Anthropic, platform.claude.com, "Vision > Resolution and token cost": the high-resolution tier is "Claude 4.7 and later models"
    // (2,576 px on the long edge, 4,784 visual tokens, one token per 28 x 28 patch). Every other model is on the standard tier (1,568
    // px, 1,568 tokens). A larger image is scaled down by the server, which moves every coordinate, so image blocks ask the server to
    // reject an oversized image instead (`oversized_image: "error"`).
    // OpenAI Responses, developers.openai.com, "Images and vision": the page does not list gpt-6.1-terra. Patches are 32 x 32 and cost
    // 1.2 tokens each. These two entries are assumptions until a real request confirms them.
    // ChatGPT plan (Codex app-server): pictures go as data URLs with no detail setting and no documented limit. The entry is the box
    // OpenAI documents for `high`: 2,048 px and 2,500 patches.

    package static let claudeHigh = DesktopImageLimit(name: "claude-high", maxLongEdge: 2_576, maxPatches: 4_784, patch: 28, tokensPerPatch: 1)
    package static let claudeStandard = DesktopImageLimit(name: "claude-standard", maxLongEdge: 1_568, maxPatches: 1_568, patch: 28, tokensPerPatch: 1)
    package static let openAI = DesktopImageLimit(name: "openai-responses", maxLongEdge: 2_576, maxPatches: 6_000, patch: 32, tokensPerPatch: 1.2)
    package static let chatGPTPlan = DesktopImageLimit(name: "chatgpt-plan", maxLongEdge: 2_048, maxPatches: 2_500, patch: 32, tokensPerPatch: 1.2)

    /// Neighbouring tiles share this many picture pixels, so a control on the seam is whole in at least one of them.
    package static let overlap = 64
    /// More points per picture pixel than this and the screen is sent in tiles.
    package static let tileAbove = 2.0
    package static let maxTiles = 3

    /// The entry of an Anthropic model: Claude 4.7 and later are on the high tier. A model id that carries no version is on the standard
    /// tier, which is the safe side.
    package static func anthropic(model: String) -> DesktopImageLimit {
        isHighTier(model: model) ? claudeHigh : claudeStandard
    }

    /// "claude-sonnet-5-5", "claude-opus-4-7", "claude-fable-5-2": the family version in the id is 4.7 or later.
    static func isHighTier(model: String) -> Bool {
        let parts = model.lowercased().split(separator: "-").map(String.init)
        guard parts.first == "claude" else { return false }
        let numbers = parts.dropFirst().compactMap { Int($0.prefix(while: \.isNumber)) }.prefix(2)
        guard let major = numbers.first else { return false }
        let minor = numbers.count > 1 ? numbers[numbers.startIndex + 1] : 0
        if major != 4 { return major > 4 }
        return minor >= 7
    }

    /// The same entry sized for a request the server refused for image size: the standard tier of Claude.
    package static func steppedDown(from limit: DesktopImageLimit) -> DesktopImageLimit? {
        limit == claudeStandard ? nil : claudeStandard
    }

    // MARK: Size and tiles

    /// The largest long edge, at most `limit.maxLongEdge` and at most `points`, whose picture is within the patch limit. Anthropic's
    /// reference rule: a binary search on the long edge with the patches rounded up.
    static func singleLongEdge(longPoints: Double, shortPoints: Double, limit: DesktopImageLimit) -> Int {
        var high = max(1, min(limit.maxLongEdge, Int(longPoints.rounded())))
        func fits(_ long: Int) -> Bool {
            let short = max(1, Int((shortPoints * Double(long) / longPoints + 1e-9).rounded(.down)))
            return limit.patches(width: long, height: short) <= limit.maxPatches
        }
        if fits(high) { return high }
        var low = 1
        while low < high {
            let mid = (low + high + 1) / 2
            if fits(mid) { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The long edge of the whole picture for `count` tiles along the long side: the largest one whose tiles (each a share of the long
    /// side plus the overlap) are within the entry.
    static func tiledLongEdge(longPoints: Double, shortPoints: Double, count: Int, limit: DesktopImageLimit) -> Int {
        func tileSize(_ whole: Int) -> (long: Int, short: Int) {
            let short = max(1, Int((shortPoints * Double(whole) / longPoints + 1e-9).rounded(.down)))
            let long = (whole + (count - 1) * overlap + count - 1) / count
            return (long, short)
        }
        func fits(_ whole: Int) -> Bool {
            let tile = tileSize(whole)
            return limit.accepts(width: tile.long, height: tile.short)
        }
        var low = 1, high = max(1, Int(longPoints.rounded()))
        while low < high {
            let mid = (low + high + 1) / 2
            if fits(mid) { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The picture of a display: its size, and its tiles when the single picture would need more than `tileAbove` points per pixel.
    /// `tiles: false` keeps one picture whatever the scale (the retry after a request the server found too large).
    package static func plan(display: DesktopRect, limit: DesktopImageLimit, tiles allowTiles: Bool = true) -> DesktopPicturePlan {
        let wide = display.width >= display.height
        let longPoints = max(display.width, display.height), shortPoints = min(display.width, display.height)
        guard longPoints > 0, shortPoints > 0 else {
            return DesktopPicturePlan(width: 1, height: 1, pointsPerPixel: 1, limit: limit.name, tiles: [], capped: false)
        }
        func size(whole long: Int) -> (width: Int, height: Int) {
            let short = max(1, Int((shortPoints * Double(long) / longPoints + 1e-9).rounded(.down)))
            return wide ? (long, short) : (short, long)
        }
        let single = singleLongEdge(longPoints: longPoints, shortPoints: shortPoints, limit: limit)
        let singleScale = longPoints / Double(single)
        guard allowTiles, singleScale > tileAbove else {
            let fit = size(whole: single)
            return DesktopPicturePlan(width: fit.width, height: fit.height, pointsPerPixel: singleScale, limit: limit.name, tiles: [], capped: false)
        }
        let wanted = Int((singleScale / tileAbove).rounded(.up))
        let count = min(maxTiles, wanted)
        let whole = tiledLongEdge(longPoints: longPoints, shortPoints: shortPoints, count: count, limit: limit)
        let fit = size(whole: whole)
        let tileLong = (whole + (count - 1) * overlap + count - 1) / count
        let stride = count > 1 ? (whole - tileLong) / (count - 1) : 0
        var tiles: [DesktopPictureTile] = []
        for index in 0..<count {
            let start = index == count - 1 ? whole - tileLong : index * stride
            tiles.append(wide ? DesktopPictureTile(x: start, y: 0, width: tileLong, height: fit.height)
                              : DesktopPictureTile(x: 0, y: start, width: fit.width, height: tileLong))
        }
        return DesktopPicturePlan(width: fit.width, height: fit.height, pointsPerPixel: longPoints / Double(whole), limit: limit.name, tiles: tiles,
                                  capped: wanted > maxTiles)
    }
}

/// One tile: a crop of the whole picture, in the pixels of the whole picture.
package struct DesktopPictureTile: Codable, Equatable, Sendable {
    package var x: Int
    package var y: Int
    package var width: Int
    package var height: Int

    package init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// How the picture of a display is made: the whole picture's size and its tiles.
package struct DesktopPicturePlan: Equatable, Sendable {
    package var width: Int
    package var height: Int
    /// Display points per picture pixel of the whole picture.
    package var pointsPerPixel: Double
    /// The name of the table entry.
    package var limit: String
    /// Empty for one picture.
    package var tiles: [DesktopPictureTile]
    /// The scale needed more tiles than `DesktopImageLimits.maxTiles`, so the count was capped.
    package var capped: Bool

    package init(width: Int, height: Int, pointsPerPixel: Double, limit: String, tiles: [DesktopPictureTile], capped: Bool) {
        self.width = width
        self.height = height
        self.pointsPerPixel = pointsPerPixel
        self.limit = limit
        self.tiles = tiles
        self.capped = capped
    }

    package var isTiled: Bool { tiles.count > 1 }
}

extension DesktopPictureMap {
    /// The size of the whole picture of a display for a model's image limit, never larger than the display in points.
    package static func pictureSize(display: DesktopRect, limit: DesktopImageLimit, tiles: Bool = true) -> (width: Int, height: Int) {
        let plan = DesktopImageLimits.plan(display: display, limit: limit, tiles: tiles)
        return (plan.width, plan.height)
    }
}

/// What the frame JSON and the Helper log say about the picture of a step.
package struct DesktopPictureFacts: Codable, Equatable, Sendable {
    package var mode: String
    package var displayWidth: Double
    package var displayHeight: Double
    package var width: Int
    package var height: Int
    package var pointsPerPixel: Double
    package var limit: String
    package var tiles: [Tile]

    package struct Tile: Codable, Equatable, Sendable {
        package var x: Int
        package var y: Int
        package var width: Int
        package var height: Int
        package var pointsPerPixel: Double
    }

    package init(display: DesktopRect, plan: DesktopPicturePlan) {
        mode = plan.isTiled ? "tiles" : "single"
        displayWidth = display.width
        displayHeight = display.height
        width = plan.width
        height = plan.height
        pointsPerPixel = plan.pointsPerPixel
        limit = plan.limit
        tiles = plan.tiles.map { Tile(x: $0.x, y: $0.y, width: $0.width, height: $0.height, pointsPerPixel: plan.pointsPerPixel) }
    }

    private func scale(_ value: Double) -> String { String(format: "%.2f", value) }

    /// "Picture 2576×1078 of 3440×1440 points, 1.34 points per pixel, single".
    package var logLine: String {
        if tiles.isEmpty {
            return "Picture \(width)×\(height) of \(Int(displayWidth))×\(Int(displayHeight)) points, \(scale(pointsPerPixel)) points per pixel, single"
        }
        return "Picture \(tiles.count) tiles of \(width)×\(height) for \(Int(displayWidth))×\(Int(displayHeight)) points, \(scale(pointsPerPixel)) points per pixel"
    }

    /// The line of the screen block in tiles mode, with the numbers filled in. Nil for one picture.
    package var tileLine: String? {
        guard tiles.count > 1 else { return nil }
        let overlap = DesktopImageLimits.overlap
        let horizontal = tiles[0].width < width
        let parts = tiles.enumerated().map { index, tile in
            horizontal ? "tile \(index + 1) is x \(tile.x) to \(tile.x + tile.width)" : "tile \(index + 1) is y \(tile.y) to \(tile.y + tile.height)"
        }
        return "The screen is sent as \(tiles.count) tiles of one \(width) × \(height) picture: \(parts.joined(separator: ", ")) (\(overlap) pixels overlap). Use pixels of the whole picture."
    }

    /// The tokens of the pictures sent for this step, by the entry's patch rule.
    package func tokens(limit: DesktopImageLimit) -> Int {
        if tiles.isEmpty { return limit.tokens(width: width, height: height) }
        return tiles.reduce(0) { $0 + limit.tokens(width: $1.width, height: $1.height) }
    }
}

/// What to do when a model request is refused because of the pictures in it. The step down is one at a time: the standard tier after an
/// image-size refusal, then the tiles merged into one picture, then the working region left out. The main picture is never dropped.
package enum DesktopPictureFallback {
    package enum Refusal: Equatable {
        /// The server refused an image for its size (a 400).
        case imageSize
        /// The server refused the whole request for its size (a 413, or a body over its limit).
        case requestSize
    }

    package enum Step: Equatable {
        case standardTier
        case mergeTiles
        case dropRegion

        package var logLine: String {
            switch self {
            case .standardTier: return "The model refused the picture's size, sending it again at the standard Claude size"
            case .mergeTiles: return "The request was too large, sending the screen again as one picture"
            case .dropRegion: return "The request was too large, sending it again without the working region"
            }
        }
    }

    /// Why a turn failed, when it was the size of a picture. Nil for every other error.
    package static func refusal(_ error: Error) -> Refusal? {
        guard let failure = error as? DesktopProviderError else { return nil }
        let text = failure.message.lowercased()
        if text.contains("http 413") || text.contains("request_too_large") || (text.contains("request") && text.contains("too large"))
            || (text.contains("request") && text.contains("exceeds the maximum")) { return .requestSize }
        if text.contains("http 400"), text.contains("image"),
           ["exceed", "too large", "dimension", "oversized", "resolution", "size"].contains(where: text.contains) { return .imageSize }
        return nil
    }

    /// The next step for a refusal, or nil when nothing is left to give up.
    package static func step(after refusal: Refusal, limit: DesktopImageLimit, tiled: Bool, hasRegion: Bool) -> Step? {
        if refusal == .imageSize, DesktopImageLimits.steppedDown(from: limit) != nil { return .standardTier }
        if tiled { return .mergeTiles }
        if hasRegion { return .dropRegion }
        return nil
    }
}
