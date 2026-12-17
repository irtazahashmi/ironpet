import AppKit
import CoreGraphics
import IronPetCore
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

struct StarShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY + rect.height * 0.04)
        let outer = min(rect.width, rect.height) * 0.54, inner = outer * 0.45
        for index in 0..<10 {
            let radius = index.isMultiple(of: 2) ? outer : inner
            let angle = CGFloat(-Double.pi / 2 + Double(index) * Double.pi / 5)
            let point = CGPoint(x: center.x + radius * CoreGraphics.cos(angle), y: center.y + radius * CoreGraphics.sin(angle))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

struct HeartShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width, h = rect.height
        path.move(to: CGPoint(x: rect.minX + w * 0.5, y: rect.maxY))
        path.addCurve(to: CGPoint(x: rect.minX, y: rect.minY + h * 0.3),
                      control1: CGPoint(x: rect.minX + w * 0.2, y: rect.minY + h * 0.82), control2: CGPoint(x: rect.minX, y: rect.minY + h * 0.58))
        path.addCurve(to: CGPoint(x: rect.minX + w * 0.5, y: rect.minY + h * 0.22),
                      control1: CGPoint(x: rect.minX, y: rect.minY - h * 0.02), control2: CGPoint(x: rect.minX + w * 0.42, y: rect.minY))
        path.addCurve(to: CGPoint(x: rect.maxX, y: rect.minY + h * 0.3),
                      control1: CGPoint(x: rect.minX + w * 0.58, y: rect.minY), control2: CGPoint(x: rect.maxX, y: rect.minY - h * 0.02))
        path.addCurve(to: CGPoint(x: rect.minX + w * 0.5, y: rect.maxY),
                      control1: CGPoint(x: rect.maxX, y: rect.minY + h * 0.58), control2: CGPoint(x: rect.minX + w * 0.8, y: rect.minY + h * 0.82))
        path.closeSubpath()
        return path
    }
}

/// The helper's companion in the chosen shape, with the flame's two tones: orange outside, a yellow core, or blue for a pause.
struct TwoToneCompanion: View {
    var companion: Config.DesktopCompanion
    var blue = false

    var body: some View {
        switch companion {
        case .flame: TwoToneFlame(blue: blue)
        case .star: tones(StarShape())
        case .heart: tones(HeartShape())
        }
    }

    private func tones<S: Shape>(_ shape: S) -> some View {
        ZStack {
            shape.fill(LinearGradient(colors: blue ? [Color(red: 0.55, green: 0.75, blue: 1), Color(red: 0.2, green: 0.4, blue: 0.95)]
                                                   : [Color(red: 1, green: 0.62, blue: 0.2), Color(red: 0.93, green: 0.36, blue: 0.1)],
                                      startPoint: .top, endPoint: .bottom))
            shape.fill(blue ? Color(red: 0.85, green: 0.93, blue: 1) : Color(red: 1, green: 0.9, blue: 0.45)).scaleEffect(0.5)
        }
    }
}

/// The companion beside the pet. Each shape grows with the flame's height and keeps the flame's states: low, follows the voice, steady,
/// blue when paused, an unlit outline when failed.
struct CompanionDrawing: View {
    var companion: Config.DesktopCompanion
    var flame: DesktopFlame

    var body: some View {
        let lit = flame.mode != .out && flame.mode != .hidden
        let blue = flame.mode == .blue
        let size: CGSize = companion == .flame
            ? CGSize(width: 14, height: 8 + 18 * flame.height)
            : CGSize(width: 12 + 14 * flame.height, height: 12 + 14 * flame.height)
        ZStack(alignment: .bottom) {
            if lit {
                TwoToneCompanion(companion: companion, blue: blue).frame(width: size.width, height: size.height)
                    .shadow(color: (blue ? Color.blue : Color.orange).opacity(0.8), radius: 3 + 4 * flame.height)
            } else {
                outline(size: CGSize(width: 14, height: 18))
            }
        }
        .frame(width: 36, height: 44, alignment: .bottom)
    }

    @ViewBuilder
    private func outline(size: CGSize) -> some View {
        let style = StrokeStyle(lineWidth: 1.5)
        switch companion {
        case .flame: FlameShape().stroke(Color.gray.opacity(0.7), style: style).frame(width: size.width, height: size.height)
        case .star: StarShape().stroke(Color.gray.opacity(0.7), style: style).frame(width: 18, height: 18)
        case .heart: HeartShape().stroke(Color.gray.opacity(0.7), style: style).frame(width: 18, height: 18)
        }
    }
}

extension NSImage {
    /// The two-tone companion (a flame unless told otherwise) as an image, for the overlay's Core Animation layers.
    @MainActor static func flame(size: CGSize, companion: Config.DesktopCompanion = .flame) -> NSImage? {
        let renderer = ImageRenderer(content: TwoToneCompanion(companion: companion).frame(width: size.width, height: size.height))
        renderer.scale = 2
        return renderer.nsImage
    }
}
