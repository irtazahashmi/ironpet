import Foundation

/// The chat backgrounds the Mac offers in Settings, as data and as a drawing. The Mac and the iPhone app both draw from this one
/// definition, so a background looks the same on both. Built-ins are drawn in code, so neither app carries image files for them. Every
/// doodle background draws the same 512 pt tile of line doodles (`ChatDoodleTile`), in its own colours. The
/// soft colours stay close to the system background in brightness, which keeps text, links and code blocks as readable as on the
/// plain background.
public enum ChatBackgrounds {
    public static let defaultID = "default"
    public static let customID = "custom"

    public struct BuiltIn: Identifiable, Sendable {
        public let id: String
        public let name: String
        /// Top and bottom colours of the gradient, as hex, for light and dark mode.
        public let light: (UInt32, UInt32)
        public let dark: (UInt32, UInt32)
        /// Line colour of the doodles, as hex, for light and dark mode. Drawn at `inkOpacity` (120% of it in dark mode). Both are low enough that a link stays at 4.5:1 or better on a stroke.
        public let lightInk: UInt32
        public let darkInk: UInt32
        public let inkOpacity: Double
        /// False for a plain gradient.
        public let hasDoodles: Bool

        public init(id: String, name: String, light: (UInt32, UInt32), dark: (UInt32, UInt32), lightInk: UInt32, darkInk: UInt32,
                    inkOpacity: Double, hasDoodles: Bool) {
            self.id = id; self.name = name; self.light = light; self.dark = dark
            self.lightInk = lightInk; self.darkInk = darkInk; self.inkOpacity = inkOpacity; self.hasDoodles = hasDoodles
        }
    }

    public static let builtIns: [BuiltIn] = [
        BuiltIn(id: "dusk", name: "Dusk", light: (0xF6F8FD, 0xEEF2FB), dark: (0x1F2233, 0x181D2B),
                lightInk: 0x000000, darkInk: 0xFFFFFF, inkOpacity: 0, hasDoodles: false),
        BuiltIn(id: "paws", name: "Paws", light: (0xF2FAF5, 0xE9F6EF), dark: (0x1A2A24, 0x15221D),
                lightInk: 0x2F6B4F, darkInk: 0xA8E0C6, inkOpacity: 0.08, hasDoodles: true),
        BuiltIn(id: "ghosts", name: "Ghosts", light: (0xF8F4FD, 0xF1ECFB), dark: (0x25203A, 0x1C1830),
                lightInk: 0x5B4A8C, darkInk: 0xC9BDF2, inkOpacity: 0.07, hasDoodles: true),
        BuiltIn(id: "chatter", name: "Chatter", light: (0xFEF7EF, 0xFBEFE2), dark: (0x2E2420, 0x241C19),
                lightInk: 0x9A5B2E, darkInk: 0xF0C7A0, inkOpacity: 0.08, hasDoodles: true),
        BuiltIn(id: "leaves", name: "Leaves", light: (0xF4F9EF, 0xEBF4E1), dark: (0x1E2818, 0x182012),
                lightInk: 0x4B7A2E, darkInk: 0xBEE3A0, inkOpacity: 0.08, hasDoodles: true),
    ]

    public static func builtIn(_ id: String) -> BuiltIn? { builtIns.first { $0.id == id } }

    /// One row of the background picker in the phone's Settings.
    public struct PickerChoice: Equatable, Sendable {
        public let id: String
        public let name: String
        public let isSelected: Bool
    }

    /// The rows of the phone's picker for the Mac's current choice: Default, every built-in, and Custom image once the Mac has one. The
    /// row that matches `current` is the selected one. Choosing a photo is a separate button below them.
    public static func pickerChoices(current: String) -> [PickerChoice] {
        var rows = [(defaultID, "Default")] + builtIns.map { ($0.id, $0.name) }
        if current == customID { rows.append((customID, "Custom image")) }
        return rows.map { PickerChoice(id: $0.0, name: $0.1, isSelected: $0.0 == current) }
    }
}

#if canImport(SwiftUI)
import SwiftUI

/// The picture behind a chat transcript. A built-in is drawn in code, `custom` shows `customImage` aspect-filled so it covers the
/// area and the overflow is cropped, and anything else, or a custom background whose image is missing, shows `fallback`. The caller
/// passes the platform's own window or system background as the fallback and the decoded image for `custom`.
public struct ChatBackgroundPicture: View {
    let id: String
    let customImage: Image?
    let fallback: Color
    let scale: CGFloat
    @Environment(\.colorScheme) private var scheme

    /// `scale` shrinks the doodles for thumbnails.
    public init(id: String, customImage: Image? = nil, fallback: Color, scale: CGFloat = 1) {
        self.id = id; self.customImage = customImage; self.fallback = fallback; self.scale = scale
    }

    public var body: some View {
        if let builtIn = ChatBackgrounds.builtIn(id) {
            BuiltInBackgroundView(builtIn: builtIn, dark: scheme == .dark, scale: scale).equatable()
        } else if id == ChatBackgrounds.customID, let customImage {
            Color.clear.overlay { customImage.resizable().scaledToFill() }.clipped()
        } else {
            fallback
        }
    }
}

/// A built-in background: the gradient and, for most, tiled doodles.
public struct BuiltInBackgroundView: View, Equatable {
    let builtIn: ChatBackgrounds.BuiltIn
    let dark: Bool
    let scale: CGFloat

    public init(builtIn: ChatBackgrounds.BuiltIn, dark: Bool, scale: CGFloat = 1) {
        self.builtIn = builtIn; self.dark = dark; self.scale = scale
    }

    public static func == (a: Self, b: Self) -> Bool { a.builtIn.id == b.builtIn.id && a.dark == b.dark && a.scale == b.scale }

    private static func color(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    public var body: some View {
        let colors = dark ? builtIn.dark : builtIn.light
        let ink = Self.color(dark ? builtIn.darkInk : builtIn.lightInk).opacity(dark ? builtIn.inkOpacity * 1.2 : builtIn.inkOpacity)
        let hasDoodles = builtIn.hasDoodles
        let scale = scale
        // The canvas draws once per size or appearance change, not while the transcript scrolls over it.
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .linearGradient(Gradient(colors: [Self.color(colors.0), Self.color(colors.1)]),
                                               startPoint: .zero, endPoint: CGPoint(x: size.width * 0.4, y: size.height)))
            guard hasDoodles else { return }
            // One tile, built once, repeated across the area. The tiles before the first one and after the last one are drawn
            // too, because their doodles reach over the edge into view.
            let tile = CGFloat(ChatDoodleTile.size) * scale
            let path = Self.tilePath(scale: scale)
            let style = StrokeStyle(lineWidth: ChatDoodleTile.lineWidth * max(scale, 0.6), lineCap: .round, lineJoin: .round)
            for row in -1...Int((size.height / tile).rounded(.up)) {
                for col in -1...Int((size.width / tile).rounded(.up)) {
                    let moved = path.applying(CGAffineTransform(translationX: CGFloat(col) * tile, y: CGFloat(row) * tile))
                    context.stroke(moved, with: .color(ink), style: style)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// Every doodle of the tile as one path at `scale`. The copies that wrap over an edge are left out: the next tile's own doodle
    /// reaches over the edge, so drawing them too would draw a doodle twice and darken it.
    static func tilePath(scale: CGFloat) -> Path {
        var all = Path()
        for place in ChatDoodleTile.placements where !place.wrap {
            let kind = ChatDoodleTile.kinds[place.kind]
            let transform = CGAffineTransform(translationX: place.x * scale, y: place.y * scale)
                .rotated(by: place.rotation * .pi / 180)
                .scaledBy(x: place.scale * scale, y: place.scale * scale)
            all.addPath(path(kind), transform: transform)
        }
        return all
    }

    /// A doodle on its unit box, from the table's path commands.
    static func path(_ kind: ChatDoodleTile.Kind) -> Path {
        var p = Path()
        for c in kind.path {
            switch Int(c[0]) {
            case 0: p.move(to: CGPoint(x: c[1], y: c[2]))
            case 1: p.addLine(to: CGPoint(x: c[1], y: c[2]))
            case 2: p.addCurve(to: CGPoint(x: c[5], y: c[6]), control1: CGPoint(x: c[1], y: c[2]), control2: CGPoint(x: c[3], y: c[4]))
            default: p.closeSubpath()
            }
        }
        return p
    }
}
#endif
