import AppKit
import SwiftUI

/// The flame of the Lantern look as vector shapes: orange outside, a yellow core. One drawing serves the lantern, the capsule, the flying
/// flame and the progress bar.
struct FlameShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width, h = rect.height
        path.move(to: CGPoint(x: rect.minX + w * 0.5, y: rect.minY))
        path.addCurve(to: CGPoint(x: rect.minX + w * 0.92, y: rect.minY + h * 0.66),
                      control1: CGPoint(x: rect.minX + w * 0.62, y: rect.minY + h * 0.26), control2: CGPoint(x: rect.minX + w * 0.92, y: rect.minY + h * 0.4))
        path.addCurve(to: CGPoint(x: rect.minX + w * 0.5, y: rect.maxY),
                      control1: CGPoint(x: rect.minX + w * 0.92, y: rect.minY + h * 0.9), control2: CGPoint(x: rect.minX + w * 0.74, y: rect.maxY))
        path.addCurve(to: CGPoint(x: rect.minX + w * 0.08, y: rect.minY + h * 0.66),
                      control1: CGPoint(x: rect.minX + w * 0.26, y: rect.maxY), control2: CGPoint(x: rect.minX + w * 0.08, y: rect.minY + h * 0.9))
        path.addCurve(to: CGPoint(x: rect.minX + w * 0.5, y: rect.minY),
                      control1: CGPoint(x: rect.minX + w * 0.08, y: rect.minY + h * 0.44), control2: CGPoint(x: rect.minX + w * 0.4, y: rect.minY + h * 0.3))
        return path
    }
}

struct TwoToneFlame: View {
    var blue = false

    var body: some View {
        ZStack(alignment: .bottom) {
            FlameShape().fill(LinearGradient(colors: blue ? [Color(red: 0.55, green: 0.75, blue: 1), Color(red: 0.2, green: 0.4, blue: 0.95)]
                                                          : [Color(red: 1, green: 0.62, blue: 0.2), Color(red: 0.93, green: 0.36, blue: 0.1)],
                                             startPoint: .top, endPoint: .bottom))
            FlameShape().fill(blue ? Color(red: 0.85, green: 0.93, blue: 1) : Color(red: 1, green: 0.9, blue: 0.45))
                .scaleEffect(0.5, anchor: .bottom).padding(.bottom, 1)
        }
    }
}

/// Small flames that follow the voice: each stands at its own fraction of the level, so the row ripples with no timer.
struct FlameRow: View {
    var level: Double
    var count = 6
    var size: CGFloat = 14
    private static let factors: [Double] = [0.55, 0.9, 0.7, 1.0, 0.62, 0.85]

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<count, id: \.self) { index in
                let height = 0.3 + 0.7 * min(1, level * Self.factors[index % Self.factors.count] * 1.2)
                TwoToneFlame().frame(width: size * 0.55, height: size * height)
            }
        }
        .frame(height: size, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

/// A lantern drawn with shapes: handle, cap, glass, base, with the flame inside.
struct LanternDrawing: View {
    var flameHeight: Double
    var lit: Bool
    var blue = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Dark metal on a light wallpaper, light metal on a dark one, and a thin outline of the other tone so it reads on any background.
        let metal = scheme == .dark ? Color(white: 0.86) : Color(white: 0.2)
        ZStack {
            // Handle
            Path { path in
                path.move(to: CGPoint(x: 11, y: 9))
                path.addCurve(to: CGPoint(x: 25, y: 9), control1: CGPoint(x: 11, y: -1), control2: CGPoint(x: 25, y: -1))
            }.stroke(metal, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            // Cap
            Path { path in
                path.move(to: CGPoint(x: 9, y: 14)); path.addLine(to: CGPoint(x: 13, y: 8)); path.addLine(to: CGPoint(x: 23, y: 8))
                path.addLine(to: CGPoint(x: 27, y: 14)); path.closeSubpath()
            }.fill(metal)
            // Glass
            RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(red: 1, green: 0.85, blue: 0.5).opacity(lit ? 0.35 : 0.12))
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(metal, lineWidth: 1.5))
                .frame(width: 20, height: 20).position(x: 18, y: 24)
            if lit {
                TwoToneFlame(blue: blue).frame(width: 10, height: 6 + 11 * flameHeight)
                    .shadow(color: (blue ? Color.blue : Color.orange).opacity(0.8), radius: 3 + 4 * flameHeight)
                    .position(x: 18, y: 30 - (6 + 11 * flameHeight) / 2 + 4)
            }
            // Base
            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(metal).frame(width: 24, height: 5).position(x: 18, y: 37)
        }
        .frame(width: 36, height: 42)
    }
}

extension NSImage {
    /// The two-tone flame as an image, for the overlay's Core Animation layers.
    @MainActor static func flame(size: CGSize) -> NSImage? {
        let renderer = ImageRenderer(content: TwoToneFlame().frame(width: size.width, height: size.height))
        renderer.scale = 2
        return renderer.nsImage
    }
}
