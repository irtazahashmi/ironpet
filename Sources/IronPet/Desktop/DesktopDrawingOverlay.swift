import AppKit
import IronPetCore

/// The `draw` tool's shapes on the Lantern overlay: Core Animation layers in one colour with a pale halo, so they read on light and
/// dark windows. The panel ignores the mouse and never takes focus, so a click goes to the app underneath.
extension DesktopOverlayCanvas {
    private static let layerName = "ironpet.drawing"
    private static let ink = NSColor(srgbRed: 1, green: 0.11, blue: 0.46, alpha: 1)

    private var drawingLayer: CALayer {
        if let found = layer?.sublayers?.first(where: { $0.name == Self.layerName }) { return found }
        let created = CALayer()
        created.name = Self.layerName
        layer?.addSublayer(created)
        return created
    }

    var hasDrawing: Bool { !(drawingLayer.sublayers ?? []).isEmpty }

    /// `shapes` are in this view's coordinates already.
    func drawShapes(_ shapes: [(DesktopDrawShape, CGRect?, [CGPoint])], animated: Bool) {
        let root = drawingLayer
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for (shape, rect, points) in shapes {
            let path = CGMutablePath()
            var labelAt: CGPoint?
            switch shape.kind {
            case .box:
                guard let rect else { continue }
                path.addRoundedRect(in: rect, cornerWidth: 6, cornerHeight: 6)
                labelAt = CGPoint(x: rect.minX, y: rect.maxY + 6)
            case .circle:
                guard let rect else { continue }
                // An ellipse that passes outside the corners of the area, so the circled thing is inside it.
                let grown = rect.insetBy(dx: -rect.width * 0.2, dy: -rect.height * 0.2)
                path.addEllipse(in: grown)
                labelAt = CGPoint(x: grown.minX, y: grown.maxY + 6)
            case .underline:
                guard let rect else { continue }
                path.move(to: CGPoint(x: rect.minX, y: rect.minY - 2))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY - 2))
                labelAt = CGPoint(x: rect.minX, y: rect.minY - 26)
            case .arrow:
                guard points.count == 2 else { continue }
                let from = points[0], to = points[1]
                path.move(to: from)
                path.addLine(to: to)
                let angle = atan2(to.y - from.y, to.x - from.x)
                for turn in [CGFloat.pi * 0.85, -CGFloat.pi * 0.85] {
                    path.move(to: to)
                    path.addLine(to: CGPoint(x: to.x + 16 * cos(angle + turn), y: to.y + 16 * sin(angle + turn)))
                }
                labelAt = CGPoint(x: from.x, y: from.y + 6)
            case .line:
                guard let first = points.first, points.count >= 2 else { continue }
                path.move(to: first)
                for point in points.dropFirst() { path.addLine(to: point) }
                labelAt = CGPoint(x: first.x, y: first.y + 6)
            case .text:
                labelAt = points.first
            }
            if shape.kind != .text {
                for (width, color) in [(CGFloat(8), NSColor.white.withAlphaComponent(0.85)), (CGFloat(4), Self.ink)] {
                    let stroke = CAShapeLayer()
                    stroke.path = path
                    stroke.fillColor = nil
                    stroke.strokeColor = color.cgColor
                    stroke.lineWidth = width
                    stroke.lineCap = .round
                    stroke.lineJoin = .round
                    root.addSublayer(stroke)
                    if animated {
                        let grow = CABasicAnimation(keyPath: "strokeEnd")
                        grow.fromValue = 0
                        grow.toValue = 1
                        grow.duration = 0.35
                        grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        stroke.add(grow, forKey: "draw")
                    }
                }
            }
            if !shape.label.isEmpty, let at = labelAt { root.addSublayer(Self.labelLayer(shape.label, at: at, scale: scale, animated: animated)) }
        }
    }

    func clearDrawing() {
        drawingLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
    }

    /// Short plain text on a dark chip. It is the only text a drawing has, and it never looks like a dialog: no buttons, no title.
    private static func labelLayer(_ text: String, at point: CGPoint, scale: CGFloat, animated: Bool) -> CALayer {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 16
        let back = CALayer()
        back.backgroundColor = NSColor(white: 0.08, alpha: 0.92).cgColor
        back.cornerRadius = 7
        back.frame = CGRect(x: point.x, y: point.y, width: width, height: 24)
        let label = CATextLayer()
        label.string = text
        label.font = font
        label.fontSize = 13
        label.foregroundColor = NSColor.white.cgColor
        label.contentsScale = scale
        label.alignmentMode = .center
        label.frame = CGRect(x: 0, y: 3, width: width, height: 18)
        back.addSublayer(label)
        if animated {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.beginTime = CACurrentMediaTime() + 0.25
            fade.fillMode = .backwards
            fade.duration = 0.15
            back.add(fade, forKey: "in")
        }
        return back
    }
}

extension DesktopMarker {
    /// Shows the shapes (screen points) on the overlay. Nothing else is touched: the Lantern keeps working.
    func drawShapes(_ shapes: [DesktopDrawShape]) {
        let panel = ensurePanelForDrawing()
        let placed = shapes.map { shape -> (DesktopDrawShape, CGRect?, [CGPoint]) in
            (shape, shape.rect.map(localRect), shape.points.map(localPoint))
        }
        canvas.drawShapes(placed, animated: !reduceMotionNow)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func clearDrawing() {
        canvas.clearDrawing()
        if !lanternShown { panel?.orderOut(nil) }
    }

    var isDrawing: Bool { canvas.hasDrawing }

    /// The draw-on animation runs unless Reduce Motion is on.
    var animatesDrawing: Bool { !reduceMotionNow }
}
