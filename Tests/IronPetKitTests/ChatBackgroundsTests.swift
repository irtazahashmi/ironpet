import SwiftUI
import XCTest
@testable import IronPetKit

/// The built-in chat backgrounds are one table that the Mac and the iPhone app both draw from, so a change to it is a change to both.
final class ChatBackgroundsTests: XCTestCase {
    func testTheTableIsTheOneTheMacShips() {
        let rows = ChatBackgrounds.builtIns.map { "\($0.id) \(String($0.light.0, radix: 16)) \(String($0.light.1, radix: 16)) \(String($0.dark.0, radix: 16)) \(String($0.dark.1, radix: 16)) \(String($0.lightInk, radix: 16)) \(String($0.darkInk, radix: 16)) \($0.inkOpacity) \($0.hasDoodles)" }
        XCTAssertEqual(rows, [
            "dusk f6f8fd eef2fb 1f2233 181d2b 0 ffffff 0.0 false",
            "paws f2faf5 e9f6ef 1a2a24 15221d 2f6b4f a8e0c6 0.08 true",
            "ghosts f8f4fd f1ecfb 25203a 1c1830 5b4a8c c9bdf2 0.07 true",
            "chatter fef7ef fbefe2 2e2420 241c19 9a5b2e f0c7a0 0.08 true",
            "leaves f4f9ef ebf4e1 1e2818 182012 4b7a2e bee3a0 0.08 true",
        ])
    }

    func testLookupAndSpecialIDs() {
        XCTAssertEqual(ChatBackgrounds.builtIn("paws")?.name, "Paws")
        XCTAssertNil(ChatBackgrounds.builtIn(ChatBackgrounds.defaultID))
        XCTAssertNil(ChatBackgrounds.builtIn(ChatBackgrounds.customID))
        XCTAssertEqual(Set(ChatBackgrounds.builtIns.map(\.id)).count, ChatBackgrounds.builtIns.count)
    }

    func testEveryDoodleHasAPath() {
        for kind in ChatDoodleTile.kinds { XCTAssertFalse(BuiltInBackgroundView.path(kind).isEmpty, kind.name) }
        XCTAssertFalse(BuiltInBackgroundView.tilePath(scale: 1).isEmpty)
    }

    // MARK: the doodle tile

    private struct TileJSON: Decodable {
        struct Kind: Decodable { let name: String; let radius: Double; let path: [[Cell]] }
        struct Placement: Decodable { let kind: String; let x: Double; let y: Double; let scale: Double; let rotation: Double; let wrap: Bool }
        /// A path command is a letter followed by numbers.
        enum Cell: Decodable {
            case op(String), number(Double)
            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let n = try? c.decode(Double.self) { self = .number(n) } else { self = .op(try c.decode(String.self)) }
            }
        }
        let size: Double, lineWidth: Double, minGap: Double, maxGap: Double
        let kinds: [Kind]
        let placements: [Placement]
    }

    /// `Resources/chat-doodles/tile.json`, the source that `scripts/gen_doodle_tile.py` writes the Swift and the Rust table from.
    private func tileJSON() throws -> TileJSON {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/chat-doodles/tile.json")
        return try JSONDecoder().decode(TileJSON.self, from: Data(contentsOf: url))
    }

    func testTheSwiftTableIsTheJSONFile() throws {
        let json = try tileJSON()
        XCTAssertEqual(ChatDoodleTile.size, json.size)
        XCTAssertEqual(ChatDoodleTile.lineWidth, json.lineWidth)
        XCTAssertEqual(ChatDoodleTile.kinds.map(\.name), json.kinds.map(\.name))
        let ops = ["M": 0.0, "L": 1, "C": 2, "Z": 3]
        for (kind, source) in zip(ChatDoodleTile.kinds, json.kinds) {
            XCTAssertEqual(kind.radius, source.radius, kind.name)
            let flat: [[Double]] = source.path.map { cells in
                cells.map { if case .op(let o) = $0 { return ops[o]! } else if case .number(let n) = $0 { return n } else { return 0 } }
            }
            XCTAssertEqual(kind.path, flat, kind.name)
        }
        XCTAssertEqual(ChatDoodleTile.placements.count, json.placements.count)
        let names = ChatDoodleTile.kinds.map(\.name)
        for (place, source) in zip(ChatDoodleTile.placements, json.placements) {
            XCTAssertEqual(names[place.kind], source.kind)
            XCTAssertEqual([place.x, place.y, place.scale, place.rotation], [source.x, source.y, source.scale, source.rotation])
            XCTAssertEqual(place.wrap, source.wrap)
        }
    }

    func testTheTileHasManyMixedDoodlesAndUsesEveryKind() {
        let originals = ChatDoodleTile.placements.filter { !$0.wrap }
        XCTAssertGreaterThanOrEqual(originals.count, 60)
        XCTAssertEqual(Set(originals.map(\.kind)), Set(ChatDoodleTile.kinds.indices), "every doodle kind is used")
        let sizes = originals.map(\.scale)
        XCTAssertLessThan(sizes.min()!, 16, "small fillers")
        XCTAssertGreaterThan(sizes.max()!, 44, "large drawings")
        XCTAssertGreaterThan(Set(originals.map(\.rotation)).count, 20, "mixed rotation")
        XCTAssertGreaterThanOrEqual(originals.map(\.rotation).min()!, -90)
    }

    /// The gap between the bounds of two doodles, round the torus, stays inside the limits for every doodle.
    func testGapsBetweenDoodlesAreSmallAndEven() throws {
        let json = try tileJSON()
        let t = ChatDoodleTile.size
        let originals = ChatDoodleTile.placements.filter { !$0.wrap }
        let bounds = originals.map { ChatDoodleTile.kinds[$0.kind].radius * $0.scale }
        var nearest = [Double](repeating: .infinity, count: originals.count)
        for i in originals.indices {
            for j in originals.indices where i != j {
                let dx = abs(originals[i].x - originals[j].x), dy = abs(originals[i].y - originals[j].y)
                let gap = hypot(min(dx, t - dx), min(dy, t - dy)) - bounds[i] - bounds[j]
                XCTAssertGreaterThanOrEqual(gap, json.minGap - 0.2, "doodles \(i) and \(j) touch")
                nearest[i] = min(nearest[i], gap)
            }
        }
        XCTAssertLessThanOrEqual(nearest.max()!, json.maxGap, "a hole in the pattern")
    }

    /// A doodle that reaches over an edge has a copy on the opposite side, so a single tile drawn into an image repeats without a seam.
    func testEveryDoodleOverAnEdgeHasItsWrapCopy() {
        let t = ChatDoodleTile.size
        let all = ChatDoodleTile.placements
        var copies = 0
        for p in all where !p.wrap {
            let r = ChatDoodleTile.kinds[p.kind].radius * p.scale
            for dx in [-t, 0, t] {
                for dy in [-t, 0, t] where dx != 0 || dy != 0 {
                    let x = p.x + dx, y = p.y + dy
                    guard x > -r, x < t + r, y > -r, y < t + r else { continue }
                    copies += 1
                    XCTAssertTrue(all.contains { $0.wrap && $0.kind == p.kind && abs($0.x - x) < 0.05 && abs($0.y - y) < 0.05 },
                                  "no wrap copy of the doodle at \(p.x), \(p.y)")
                }
            }
        }
        XCTAssertEqual(all.filter(\.wrap).count, copies)
        XCTAssertGreaterThan(copies, 0)
    }

    /// The doodles are drawn at an opacity that stays visible, and a link on a stroke stays at 4.5:1 or better.
    func testLinksStayReadableOnADoodleStroke() {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func rgb(_ hex: UInt32) -> [Double] { [Double((hex >> 16) & 0xFF), Double((hex >> 8) & 0xFF), Double(hex & 0xFF)] }
        func luminance(_ c: [Double]) -> Double { 0.2126 * lin(c[0] / 255) + 0.7152 * lin(c[1] / 255) + 0.0722 * lin(c[2] / 255) }
        func ratio(_ a: [Double], _ b: [Double]) -> Double { let x = luminance(a), y = luminance(b); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
        // The system link colour is about this in each appearance.
        let linkLight: [Double] = [0, 0x5A, 0xC8], linkDark: [Double] = [0x4D, 0xA3, 0xFF]
        for b in ChatBackgrounds.builtIns where b.hasDoodles {
            XCTAssertGreaterThanOrEqual(b.inkOpacity, 0.07, "\(b.id) doodles are visible")
            for (dark, link, colors, ink, alpha) in [(false, linkLight, [b.light.0, b.light.1], b.lightInk, b.inkOpacity),
                                                     (true, linkDark, [b.dark.0, b.dark.1], b.darkInk, b.inkOpacity * 1.2)] {
                for color in colors {
                    let stroke = zip(rgb(ink), rgb(color)).map { $0 * alpha + $1 * (1 - alpha) }
                    XCTAssertGreaterThanOrEqual(ratio(link, stroke), 4.5, "\(b.id) \(dark ? "dark" : "light") link on a stroke")
                }
            }
        }
    }
}
