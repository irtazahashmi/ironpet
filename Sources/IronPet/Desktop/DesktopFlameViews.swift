import AppKit
import CoreGraphics
import IronPetCore
import SwiftUI

/// The flame as a vector shape: orange outside, a yellow core. One drawing serves the avatar and the flying flame.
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
    var body: some View {
        ZStack(alignment: .bottom) {
            FlameShape().fill(LinearGradient(colors: [Color(red: 1, green: 0.62, blue: 0.2), Color(red: 0.93, green: 0.36, blue: 0.1)],
                                             startPoint: .top, endPoint: .bottom))
            FlameShape().fill(Color(red: 1, green: 0.9, blue: 0.45))
                .scaleEffect(0.5, anchor: .bottom).padding(.bottom, 1)
        }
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

/// The helper's companion in the chosen shape, with the flame's two tones: orange outside, a yellow core.
struct TwoToneCompanion: View {
    var companion: Config.DesktopCompanion

    var body: some View {
        switch companion {
        case .flame: TwoToneFlame()
        case .star: tones(StarShape())
        case .heart: tones(HeartShape())
        }
    }

    private func tones<S: Shape>(_ shape: S) -> some View {
        ZStack {
            shape.fill(LinearGradient(colors: [Color(red: 1, green: 0.62, blue: 0.2), Color(red: 0.93, green: 0.36, blue: 0.1)],
                                      startPoint: .top, endPoint: .bottom))
            shape.fill(Color(red: 1, green: 0.9, blue: 0.45)).scaleEffect(0.5)
        }
    }
}

/// The avatar's body: the companion in the chosen shape at one fixed size, lit, or an unlit grey outline when it failed. The body never
/// follows the voice.
struct AvatarBody: View {
    var companion: Config.DesktopCompanion
    var look: DesktopAvatarLook

    /// The body's size. One value for every look.
    static func size(_ companion: Config.DesktopCompanion) -> CGSize {
        companion == .flame ? CGSize(width: 16, height: 24) : CGSize(width: 22, height: 22)
    }

    var body: some View {
        let size = Self.size(companion)
        if look == .failed {
            outline.frame(width: size.width, height: size.height)
        } else {
            TwoToneCompanion(companion: companion).frame(width: size.width, height: size.height)
                .shadow(color: Color.orange.opacity(0.8), radius: 5)
        }
    }

    @ViewBuilder
    private var outline: some View {
        let style = StrokeStyle(lineWidth: 1.5)
        switch companion {
        case .flame: FlameShape().stroke(Color.gray.opacity(0.7), style: style)
        case .star: StarShape().stroke(Color.gray.opacity(0.7), style: style)
        case .heart: HeartShape().stroke(Color.gray.opacity(0.7), style: style)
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
