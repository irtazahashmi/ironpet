import AppKit
import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO

// Renders the 60fps 1920x1200 looping macOS desktop hero preview (intro.mp4 + intro.jpg)
// showcasing Ghost living on the desktop: prepping a call from local Memory, drafting an email
// with explicit approval before sending, and supervising Claude Code with Allow / Deny.
//
// Usage:
//   swiftc -O tools/make_hero_preview.swift -o /tmp/make_hero_preview
//   /tmp/make_hero_preview <repoRoot> <output.mp4> <poster.jpg>

let W = 1920
let H = 1200
let FPS = 60
let DURATION: Double = 24.0
let TOTAL_FRAMES = Int(DURATION * Double(FPS))

let cs = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: cs, components: [r, g, b, a])!
}

func nsColor(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
    min(max(v, lo), hi)
}

func smoothstep(_ t: Double) -> Double {
    let x = clamp(t, 0, 1)
    return x * x * (3.0 - 2.0 * x)
}

func easeOutCubic(_ t: Double) -> Double {
    let x = clamp(t, 0, 1)
    let inv = 1.0 - x
    return 1.0 - inv * inv * inv
}

func easeInOutCubic(_ t: Double) -> Double {
    let x = clamp(t, 0, 1)
    return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
}

/// Convert top-down coordinates (topY from top edge) to CoreGraphics bottom-up rect.
func topRect(_ x: CGFloat, _ topY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x, y: CGFloat(H) - topY - h, width: w, height: h)
}

func topPoint(_ x: CGFloat, _ topY: CGFloat) -> CGPoint {
    CGPoint(x: x, y: CGFloat(H) - topY)
}

func makeFont(size: CGFloat, weight: NSFont.Weight, rounded: Bool = false, mono: Bool = false) -> NSFont {
    if mono {
        return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    if rounded, let desc = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: desc, size: size) {
        return f
    }
    return base
}

func measureText(_ string: String, font: NSFont, kern: CGFloat = 0) -> CGSize {
    var attrs: [NSAttributedString.Key: Any] = [.font: font]
    if kern != 0 { attrs[.kern] = kern }
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
    let rect = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    return CGSize(width: max(w, rect.width), height: ascent + descent)
}

/// Draw single-line text using top-down baseline position (baselineTopY = distance from top of canvas).
@discardableResult
func drawText(
    _ string: String,
    in ctx: CGContext,
    x: CGFloat,
    baselineTopY: CGFloat,
    font: NSFont,
    color: NSColor,
    align: NSTextAlignment = .left,
    kern: CGFloat = 0,
    strikethrough: Bool = false
) -> CGFloat {
    var attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
    ]
    if kern != 0 { attrs[.kern] = kern }
    if strikethrough {
        attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        attrs[.strikethroughColor] = color
    }
    let attr = NSAttributedString(string: string, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attr)
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    let drawX: CGFloat
    switch align {
    case .center: drawX = x - width / 2.0
    case .right: drawX = x - width
    default: drawX = x
    }
    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: drawX, y: CGFloat(H) - baselineTopY)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
    return width
}

func fillRoundedRect(
    in ctx: CGContext,
    rect: CGRect,
    radius: CGFloat,
    fill: CGColor? = nil,
    stroke: CGColor? = nil,
    lineWidth: CGFloat = 1.0,
    shadow: (offset: CGSize, blur: CGFloat, color: CGColor)? = nil
) {
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    if let fill {
        ctx.saveGState()
        if let shadow {
            ctx.setShadow(offset: shadow.offset, blur: shadow.blur, color: shadow.color)
        }
        ctx.addPath(path)
        ctx.setFillColor(fill)
        ctx.fillPath()
        ctx.restoreGState()
    }
    if let stroke {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()
        ctx.restoreGState()
    }
}

func createContext(width: Int, height: Int) -> CGContext {
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else {
        fatalError("Failed to create CGContext")
    }
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func loadCGImage(_ path: String) -> CGImage {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        fatalError("Failed to load image: \(path)")
    }
    return img
}

// MARK: - Ghost Sprite Atlas (8 cols x 13 rows of 192x208 cells)

struct AnimRow {
    let index: Int
    let durations: [Double]
    let loops: Bool
}

enum GhostRows {
    static let idle = AnimRow(index: 0, durations: [0.28, 0.11, 0.11, 0.14, 0.14, 0.32], loops: true)
    static let runRight = AnimRow(index: 1, durations: [0.10, 0.10, 0.10, 0.10, 0.10, 0.10, 0.10, 0.14], loops: true)
    static let runLeft = AnimRow(index: 2, durations: [0.10, 0.10, 0.10, 0.10, 0.10, 0.10, 0.10, 0.14], loops: true)
    static let waving = AnimRow(index: 3, durations: [0.14, 0.14, 0.14, 0.24], loops: true)
    static let jumping = AnimRow(index: 4, durations: [0.12, 0.12, 0.12, 0.14, 0.22], loops: true)
    static let waiting = AnimRow(index: 6, durations: [0.15, 0.15, 0.15, 0.15, 0.15, 0.26], loops: true)
    static let working = AnimRow(index: 7, durations: [0.12, 0.12, 0.12, 0.12, 0.12, 0.20], loops: true)
}

final class SpriteAtlas {
    let sheet: CGImage
    var cache: [Int: CGImage] = [:]

    init(path: String) {
        self.sheet = loadCGImage(path)
    }

    func cell(row: Int, col: Int) -> CGImage {
        let key = row * 16 + col
        if let hit = cache[key] { return hit }
        let crop = CGRect(x: col * 192, y: row * 208, width: 192, height: 208)
        let img = sheet.cropping(to: crop)!
        cache[key] = img
        return img
    }

    func frame(for anim: AnimRow, time: Double) -> CGImage {
        let total = anim.durations.reduce(0, +)
        var t = anim.loops ? time.truncatingRemainder(dividingBy: total) : min(time, total - 0.001)
        if t < 0 { t += total }
        var acc = 0.0
        for (i, d) in anim.durations.enumerated() {
            acc += d
            if t < acc { return cell(row: anim.index, col: i) }
        }
        return cell(row: anim.index, col: anim.durations.count - 1)
    }
}

// MARK: - Serene Illustrated macOS Wallpaper (misty sage hills + pale warm sun)

func renderWallpaper() -> CGImage {
    let ctx = createContext(width: W, height: H)
    let w = CGFloat(W)
    let h = CGFloat(H)

    // 1. Sky gradient: misty sage top -> soft pale cream horizon
    let skyColors = [
        rgba(0.925, 0.914, 0.875), // bottom warm sand horizon
        rgba(0.878, 0.908, 0.888), // mid soft sage mist
        rgba(0.822, 0.878, 0.858), // top serene sage sky
    ] as CFArray
    if let g = CGGradient(colorsSpace: cs, colors: skyColors, locations: [0.0, 0.56, 1.0]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [])
    }

    // 2. Soft pale warm sun in upper-right sky
    let sunCenter = topPoint(1572, 122)
    let sunGlow = [
        rgba(0.985, 0.955, 0.875, 0.48),
        rgba(0.985, 0.955, 0.875, 0.0),
    ] as CFArray
    if let g = CGGradient(colorsSpace: cs, colors: sunGlow, locations: [0, 1]) {
        ctx.drawRadialGradient(g, startCenter: sunCenter, startRadius: 34, endCenter: sunCenter, endRadius: 150, options: [])
    }
    ctx.setFillColor(rgba(0.975, 0.948, 0.865, 0.96))
    ctx.fillEllipse(in: CGRect(x: sunCenter.x - 46, y: sunCenter.y - 46, width: 92, height: 92))

    // 3. Distant misty hill layer
    let hill1 = CGMutablePath()
    hill1.move(to: CGPoint(x: 0, y: 0))
    hill1.addLine(to: topPoint(0, 742))
    hill1.addCurve(to: topPoint(720, 668), control1: topPoint(240, 648), control2: topPoint(490, 650))
    hill1.addCurve(to: topPoint(1420, 720), control1: topPoint(960, 690), control2: topPoint(1180, 756))
    hill1.addCurve(to: topPoint(w, 650), control1: topPoint(1630, 686), control2: topPoint(1800, 636))
    hill1.addLine(to: CGPoint(x: w, y: 0))
    hill1.closeSubpath()
    ctx.addPath(hill1)
    ctx.setFillColor(rgba(0.752, 0.828, 0.806))
    ctx.fillPath()

    // 4. Mid rolling hill layer
    let hill2 = CGMutablePath()
    hill2.move(to: CGPoint(x: 0, y: 0))
    hill2.addLine(to: topPoint(0, 912))
    hill2.addCurve(to: topPoint(690, 888), control1: topPoint(220, 824), control2: topPoint(450, 854))
    hill2.addCurve(to: topPoint(1380, 922), control1: topPoint(940, 924), control2: topPoint(1150, 964))
    hill2.addCurve(to: topPoint(w, 818), control1: topPoint(1600, 882), control2: topPoint(1760, 814))
    hill2.addLine(to: CGPoint(x: w, y: 0))
    hill2.closeSubpath()
    ctx.addPath(hill2)
    ctx.setFillColor(rgba(0.545, 0.675, 0.648))
    ctx.fillPath()

    // 5. Foreground deep sage-slate hill
    let hill3 = CGMutablePath()
    hill3.move(to: CGPoint(x: 0, y: 0))
    hill3.addLine(to: topPoint(0, 1054))
    hill3.addCurve(to: topPoint(740, 1022), control1: topPoint(240, 1004), control2: topPoint(500, 988))
    hill3.addCurve(to: topPoint(1450, 1074), control1: topPoint(1010, 1060), control2: topPoint(1220, 1110))
    hill3.addCurve(to: topPoint(w, 990), control1: topPoint(1660, 1044), control2: topPoint(1800, 998))
    hill3.addLine(to: CGPoint(x: w, y: 0))
    hill3.closeSubpath()
    ctx.addPath(hill3)
    ctx.setFillColor(rgba(0.376, 0.514, 0.492))
    ctx.fillPath()

    return ctx.makeImage()!
}

// MARK: - Shared UI Primitives

func drawPawIcon(in ctx: CGContext, center: CGPoint, scale: CGFloat, color: CGColor) {
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(color)
    // Main pad
    ctx.fillEllipse(in: CGRect(x: -5.2, y: -5.5, width: 10.4, height: 8.2))
    // 4 toes
    ctx.fillEllipse(in: CGRect(x: -8.2, y: 1.5, width: 4.0, height: 4.8))
    ctx.fillEllipse(in: CGRect(x: -4.0, y: 4.2, width: 4.0, height: 5.0))
    ctx.fillEllipse(in: CGRect(x: 0.4, y: 4.2, width: 4.0, height: 5.0))
    ctx.fillEllipse(in: CGRect(x: 4.4, y: 1.5, width: 4.0, height: 4.8))
    ctx.restoreGState()
}

func drawMenuBar(in ctx: CGContext, activeApp: String) {
    let bar = topRect(0, 0, CGFloat(W), 38)
    ctx.setFillColor(rgba(0.96, 0.975, 0.97, 0.78))
    ctx.fill(bar)
    ctx.setFillColor(rgba(0.11, 0.14, 0.15, 0.08))
    ctx.fill(topRect(0, 38, CGFloat(W), 1))

    let boldFont = makeFont(size: 16, weight: .semibold)
    let regFont = makeFont(size: 15.5, weight: .regular)
    let ink = nsColor(0.10, 0.12, 0.14)
    let muted = nsColor(0.18, 0.22, 0.24)

    var x: CGFloat = 24
    x += drawText(activeApp, in: ctx, x: x, baselineTopY: 24, font: boldFont, color: ink) + 24
    for m in ["File", "Edit", "View", "Window"] {
        x += drawText(m, in: ctx, x: x, baselineTopY: 24, font: regFont, color: muted) + 22
    }

    let clockW = drawText("Tue 10:50", in: ctx, x: CGFloat(W) - 24, baselineTopY: 24, font: makeFont(size: 15.5, weight: .medium), color: ink, align: .right)
    drawPawIcon(in: ctx, center: topPoint(CGFloat(W) - 24 - clockW - 22, 19), scale: 1.05, color: rgba(0.12, 0.14, 0.16))
}

func drawDock(in ctx: CGContext) {
    let dockW: CGFloat = 532
    let dockH: CGFloat = 80
    let dockX = (CGFloat(W) - dockW) / 2.0
    let dockTopY = CGFloat(H) - dockH - 16
    let dockRect = topRect(dockX, dockTopY, dockW, dockH)

    fillRoundedRect(
        in: ctx,
        rect: dockRect,
        radius: 22,
        fill: rgba(0.95, 0.96, 0.96, 0.68),
        stroke: rgba(1, 1, 1, 0.55),
        lineWidth: 1.2,
        shadow: (CGSize(width: 0, height: -8), 24, rgba(0.05, 0.12, 0.11, 0.22))
    )

    let colors: [CGColor] = [
        rgba(0.32, 0.50, 0.68), // Calendar
        rgba(0.20, 0.56, 0.44), // Notes
        rgba(0.76, 0.36, 0.24), // Mail
        rgba(0.22, 0.48, 0.88), // Messages
        rgba(0.45, 0.34, 0.68), // ironpet
        rgba(0.84, 0.62, 0.20), // Files
        rgba(0.26, 0.29, 0.33), // Terminal
    ]

    let iconSize: CGFloat = 58
    let gap: CGFloat = 14
    let startX = dockX + 20
    let iconTopY = dockTopY + 11

    for (i, c) in colors.enumerated() {
        let ix = startX + CGFloat(i) * (iconSize + gap)
        let r = topRect(ix, iconTopY, iconSize, iconSize)
        fillRoundedRect(in: ctx, rect: r, radius: 14, fill: c, shadow: (CGSize(width: 0, height: -2), 6, rgba(0, 0, 0, 0.16)))

        ctx.saveGState()
        ctx.setStrokeColor(rgba(1, 1, 1, 0.92))
        ctx.setFillColor(rgba(1, 1, 1, 0.92))
        ctx.setLineWidth(2.6)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let cx = r.midX, cy = r.midY
        switch i {
        case 0: // Plus / Calendar
            ctx.move(to: CGPoint(x: cx - 10, y: cy)); ctx.addLine(to: CGPoint(x: cx + 10, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy - 10)); ctx.addLine(to: CGPoint(x: cx, y: cy + 10))
            ctx.strokePath()
        case 1: // Notes lines
            for dy: CGFloat in [-8, 0, 8] {
                ctx.move(to: CGPoint(x: cx - 11, y: cy + dy)); ctx.addLine(to: CGPoint(x: cx + (dy == -8 ? 5 : 11), y: cy + dy))
            }
            ctx.strokePath()
        case 2: // Mail envelope
            let er = CGRect(x: cx - 12, y: cy - 8, width: 24, height: 16)
            ctx.stroke(er)
            ctx.move(to: CGPoint(x: er.minX, y: er.maxY)); ctx.addLine(to: CGPoint(x: cx, y: cy - 1)); ctx.addLine(to: CGPoint(x: er.maxX, y: er.maxY))
            ctx.strokePath()
        case 3: // Chat bubble
            let br = CGRect(x: cx - 12, y: cy - 7, width: 24, height: 16)
            ctx.addPath(CGPath(roundedRect: br, cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.strokePath()
        case 4: // Paw (ironpet)
            drawPawIcon(in: ctx, center: CGPoint(x: cx, y: cy), scale: 1.5, color: rgba(1, 1, 1, 0.95))
        case 5: // Doc
            let dr = CGRect(x: cx - 9, y: cy - 11, width: 18, height: 22)
            ctx.addPath(CGPath(roundedRect: dr, cornerWidth: 3, cornerHeight: 3, transform: nil))
            ctx.strokePath()
        default: // Terminal >_
            ctx.move(to: CGPoint(x: cx - 10, y: cy + 6)); ctx.addLine(to: CGPoint(x: cx - 3, y: cy)); ctx.addLine(to: CGPoint(x: cx - 10, y: cy - 6))
            ctx.move(to: CGPoint(x: cx + 1, y: cy - 6)); ctx.addLine(to: CGPoint(x: cx + 10, y: cy - 6))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

func drawStationaryCursor(in ctx: CGContext, x: CGFloat, topY: CGFloat) {
    let p = topPoint(x, topY)
    ctx.saveGState()
    ctx.translateBy(x: p.x, y: p.y)
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 0, y: 0))
    path.addLine(to: CGPoint(x: 0, y: -22))
    path.addLine(to: CGPoint(x: 5.5, y: -17))
    path.addLine(to: CGPoint(x: 9.5, y: -25))
    path.addLine(to: CGPoint(x: 12.8, y: -23.4))
    path.addLine(to: CGPoint(x: 8.8, y: -15.6))
    path.addLine(to: CGPoint(x: 15.5, y: -15.6))
    path.closeSubpath()

    ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 4, color: rgba(0, 0, 0, 0.28))
    ctx.addPath(path)
    ctx.setFillColor(rgba(0.10, 0.12, 0.15))
    ctx.fillPath()
    ctx.addPath(path)
    ctx.setStrokeColor(rgba(1, 1, 1, 0.95))
    ctx.setLineWidth(1.8)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()
}

func drawTrafficLights(in ctx: CGContext, x: CGFloat, centerTopY: CGFloat, active: Bool) {
    let colors: [CGColor] = active
        ? [rgba(1.0, 0.37, 0.34), rgba(0.996, 0.737, 0.18), rgba(0.157, 0.784, 0.25)]
        : [rgba(0.80, 0.81, 0.83), rgba(0.80, 0.81, 0.83), rgba(0.80, 0.81, 0.83)]
    for (i, c) in colors.enumerated() {
        let cx = x + CGFloat(i) * 22
        let pt = topPoint(cx, centerTopY)
        ctx.setFillColor(c)
        ctx.fillEllipse(in: CGRect(x: pt.x - 6.5, y: pt.y - 6.5, width: 13, height: 13))
    }
}

func drawWindowFrame(
    in ctx: CGContext,
    rect: CGRect,
    title: String,
    active: Bool,
    dark: Bool = false,
    topY: CGFloat
) {
    let fill = dark ? rgba(0.115, 0.128, 0.155) : rgba(1.0, 1.0, 1.0)
    let barFill = dark ? rgba(0.155, 0.172, 0.205) : rgba(0.968, 0.968, 0.965)
    let border = dark ? rgba(1, 1, 1, 0.10) : rgba(0.10, 0.12, 0.15, 0.10)

    fillRoundedRect(
        in: ctx,
        rect: rect,
        radius: 16,
        fill: fill,
        shadow: (CGSize(width: 0, height: -20), 46, rgba(0.05, 0.11, 0.12, active ? 0.26 : 0.16))
    )

    // Clip title bar to top rounded corners
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 16, cornerHeight: 16, transform: nil))
    ctx.clip()
    ctx.setFillColor(barFill)
    ctx.fill(topRect(rect.minX, topY, rect.width, 48))
    ctx.setFillColor(dark ? rgba(1, 1, 1, 0.08) : rgba(0.10, 0.12, 0.15, 0.08))
    ctx.fill(topRect(rect.minX, topY + 48, rect.width, 1))
    ctx.restoreGState()

    drawTrafficLights(in: ctx, x: rect.minX + 24, centerTopY: topY + 24, active: active)
    drawText(
        title,
        in: ctx,
        x: rect.minX + 94,
        baselineTopY: topY + 30,
        font: makeFont(size: 17, weight: .semibold),
        color: dark ? nsColor(0.86, 0.89, 0.94) : nsColor(0.13, 0.15, 0.18)
    )

    fillRoundedRect(in: ctx, rect: rect, radius: 16, stroke: border, lineWidth: 1.2)
}

func drawFocusHighlight(
    in ctx: CGContext,
    rect: CGRect,
    radius: CGFloat,
    label: String,
    labelAbove: Bool = true,
    alignRight: Bool = false,
    alpha: CGFloat,
    accent: CGColor = rgba(0.95, 0.48, 0.12)
) {
    guard alpha > 0.01 else { return }
    ctx.saveGState()
    ctx.setAlpha(alpha)

    // Warm outer halo glow
    let haloRect = rect.insetBy(dx: -4, dy: -4)
    let haloPath = CGPath(roundedRect: haloRect, cornerWidth: radius + 4, cornerHeight: radius + 4, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 18, color: rgba(0.96, 0.50, 0.14, 0.55))
    ctx.addPath(haloPath)
    ctx.setStrokeColor(accent)
    ctx.setLineWidth(3.0)
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp dark pill tooltip
    let font = makeFont(size: 14.5, weight: .semibold)
    let textW = measureText(label, font: font).width
    let pillW = textW + 28
    let pillH: CGFloat = 32
    let rawX = alignRight ? (rect.maxX - pillW) : rect.minX
    let pillX = min(max(rawX, 24), CGFloat(W) - pillW - 24)
    let pillY = labelAbove ? (rect.maxY + 12) : (rect.minY - pillH - 12)
    let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

    fillRoundedRect(
        in: ctx,
        rect: pillRect,
        radius: 10,
        fill: rgba(0.10, 0.12, 0.15, 0.94),
        shadow: (CGSize(width: 0, height: -4), 12, rgba(0, 0, 0, 0.25))
    )
    let baselineTopY = CGFloat(H) - (pillRect.midY - 5)
    drawText(label, in: ctx, x: pillRect.midX, baselineTopY: baselineTopY, font: font, color: nsColor(1, 1, 1), align: .center)

    ctx.restoreGState()
}

// MARK: - Window 1: ironpet (Memory & Inbox) — Left Side

func drawIronPetWindow(in ctx: CGContext, t: Double, active: Bool) {
    let winX: CGFloat = 76
    let winTopY: CGFloat = 148
    let winW: CGFloat = 940
    let winH: CGFloat = 784
    let winRect = topRect(winX, winTopY, winW, winH)

    drawWindowFrame(in: ctx, rect: winRect, title: "ironpet  ·  Memory & Inbox", active: active, topY: winTopY)

    // Sidebar
    let sideW: CGFloat = 194
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: winRect, cornerWidth: 16, cornerHeight: 16, transform: nil))
    ctx.clip()
    ctx.setFillColor(rgba(0.965, 0.966, 0.972))
    ctx.fill(topRect(winX, winTopY + 49, sideW, winH - 49))
    ctx.setFillColor(rgba(0.10, 0.12, 0.15, 0.07))
    ctx.fill(topRect(winX + sideW, winTopY + 49, 1, winH - 49))
    ctx.restoreGState()

    let navItems = ["Chat", "Memory", "Inbox", "Meetings", "Agents", "Watchers"]
    let activeNav = t >= 6.1 && t < 7.8 ? "Inbox" : "Memory"
    for (i, item) in navItems.enumerated() {
        let itemTop = winTopY + 68 + CGFloat(i) * 44
        let isSel = item == activeNav
        if isSel {
            fillRoundedRect(in: ctx, rect: topRect(winX + 14, itemTop, sideW - 28, 36), radius: 9, fill: rgba(0.145, 0.388, 0.922, 0.12))
        }
        drawText(
            item,
            in: ctx,
            x: winX + 30,
            baselineTopY: itemTop + 24,
            font: makeFont(size: 16, weight: isSel ? .semibold : .medium),
            color: isSel ? nsColor(0.145, 0.388, 0.922) : nsColor(0.32, 0.36, 0.42)
        )
    }

    // Main content area
    let mainX = winX + sideW + 32
    let mainW = winW - sideW - 64

    // Kicker + Person header
    drawText("MEMORY  ·  PERSON", in: ctx, x: mainX, baselineTopY: winTopY + 90, font: makeFont(size: 12.5, weight: .semibold), color: nsColor(0.45, 0.50, 0.56), kern: 0.9)
    drawText("Maya Chen", in: ctx, x: mainX, baselineTopY: winTopY + 132, font: makeFont(size: 32, weight: .bold, rounded: true), color: nsColor(0.10, 0.12, 0.15))

    // Badge "11:00 Call · In 10 min"
    let badgeRect = topRect(mainX + mainW - 196, winTopY + 98, 196, 32)
    fillRoundedRect(in: ctx, rect: badgeRect, radius: 16, fill: rgba(0.96, 0.62, 0.10, 0.16))
    drawText("11:00 call · in 10 min", in: ctx, x: badgeRect.midX, baselineTopY: winTopY + 119, font: makeFont(size: 13.5, weight: .semibold), color: nsColor(0.68, 0.38, 0.04), align: .center)

    drawText("Linked project: Lighthouse  ·  Stored locally in ~/.ironpet", in: ctx, x: mainX, baselineTopY: winTopY + 162, font: makeFont(size: 14.5, weight: .regular), color: nsColor(0.42, 0.46, 0.52))

    // Card 1: Maya's Memory Facts
    let memCardTop = winTopY + 188
    let memCardRect = topRect(mainX, memCardTop, mainW, 244)
    fillRoundedRect(in: ctx, rect: memCardRect, radius: 14, fill: rgba(0.982, 0.980, 0.974), stroke: rgba(0.10, 0.12, 0.15, 0.08), lineWidth: 1.0)

    drawText("LEARNED FROM PAST CHATS & MEETINGS", in: ctx, x: mainX + 20, baselineTopY: memCardTop + 30, font: makeFont(size: 12, weight: .semibold), color: nsColor(0.45, 0.50, 0.56), kern: 0.8)

    let factReveal = smoothstep((t - 4.5) / 1.0)
    let facts: [(String, String, Double)] = [
        ("Waiting on revised Q3 timeline before Friday", "Tue Design Review", 0.0),
        ("Owns Lighthouse repo and signs off release builds", "Chat memory", 0.35),
        ("Prefers short bullet briefs over long status docs", "Preference", 0.65),
    ]
    for (idx, f) in facts.enumerated() {
        let rowTop = memCardTop + 48 + CGFloat(idx) * 60
        let a = t < 4.4 ? 0.88 : CGFloat(0.88 + 0.12 * clamp((factReveal - f.2) * 2.5, 0, 1))
        let highlight = t >= 4.7 && t < 7.8 && idx == 0 ? CGFloat(smoothstep((t - 4.7) / 0.35)) : 0
        let rowRect = topRect(mainX + 16, rowTop, mainW - 32, 50)
        fillRoundedRect(
            in: ctx,
            rect: rowRect,
            radius: 10,
            fill: highlight > 0 ? rgba(0.99, 0.94, 0.85, 0.4 + 0.6 * highlight) : rgba(1, 1, 1, a),
            stroke: highlight > 0 ? rgba(0.92, 0.56, 0.12, 0.45 * highlight) : rgba(0.10, 0.12, 0.15, 0.07)
        )
        ctx.setFillColor(idx == 0 ? rgba(0.90, 0.54, 0.08) : rgba(0.145, 0.388, 0.922))
        let dot = topPoint(mainX + 34, rowTop + 25)
        ctx.fillEllipse(in: CGRect(x: dot.x - 4, y: dot.y - 4, width: 8, height: 8))
        drawText(f.0, in: ctx, x: mainX + 48, baselineTopY: rowTop + 30, font: makeFont(size: 15.5, weight: .medium), color: nsColor(0.12, 0.14, 0.17))
        drawText(f.1, in: ctx, x: mainX + mainW - 30, baselineTopY: rowTop + 30, font: makeFont(size: 13, weight: .medium), color: nsColor(0.46, 0.50, 0.56), align: .right)
    }

    // Card 2: Today's Inbox (Updates live as Ghost completes each beat!)
    let inboxTop = winTopY + 462
    let inboxRect = topRect(mainX, inboxTop, mainW, 286)
    fillRoundedRect(in: ctx, rect: inboxRect, radius: 14, fill: rgba(0.982, 0.980, 0.974), stroke: rgba(0.10, 0.12, 0.15, 0.08), lineWidth: 1.0)
    drawText("TODAY'S INBOX", in: ctx, x: mainX + 20, baselineTopY: inboxTop + 30, font: makeFont(size: 12, weight: .semibold), color: nsColor(0.45, 0.50, 0.56), kern: 0.8)

    let briefDone = t >= 6.2
    let samDone = t >= 11.9
    let ciDone = t >= 17.6

    let inboxItems: [(String, String, Bool)] = [
        ("Prep 11:00 call brief for Maya Chen", briefDone ? "Brief pinned from Memory" : "From Memory & Tue meeting", briefDone),
        ("Reply to Sam Rivera on Q4 budget", samDone ? "Sent after your approval" : "Flagged by Mail watcher", samDone),
        ("Claude Code · demo-app flaky login test", ciDone ? "24 tests passed (2.1s)" : "Waiting for npm test approval", ciDone),
    ]

    for (idx, item) in inboxItems.enumerated() {
        let rowTop = inboxTop + 50 + CGFloat(idx) * 72
        let rowRect = topRect(mainX + 16, rowTop, mainW - 32, 60)
        fillRoundedRect(
            in: ctx,
            rect: rowRect,
            radius: 11,
            fill: item.2 ? rgba(0.92, 0.98, 0.94) : rgba(1, 1, 1),
            stroke: item.2 ? rgba(0.12, 0.65, 0.36, 0.30) : rgba(0.10, 0.12, 0.15, 0.08)
        )
        // Check circle
        let cPt = topPoint(mainX + 42, rowTop + 30)
        if item.2 {
            ctx.setFillColor(rgba(0.11, 0.64, 0.36))
            ctx.fillEllipse(in: CGRect(x: cPt.x - 10, y: cPt.y - 10, width: 20, height: 20))
            ctx.saveGState()
            ctx.setStrokeColor(rgba(1, 1, 1))
            ctx.setLineWidth(2.4)
            ctx.setLineCap(.round); ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: cPt.x - 4.5, y: cPt.y - 0.5))
            ctx.addLine(to: CGPoint(x: cPt.x - 1, y: cPt.y - 4))
            ctx.addLine(to: CGPoint(x: cPt.x + 5, y: cPt.y + 3.5))
            ctx.strokePath()
            ctx.restoreGState()
        } else {
            ctx.setStrokeColor(rgba(0.55, 0.60, 0.66))
            ctx.setLineWidth(1.8)
            ctx.strokeEllipse(in: CGRect(x: cPt.x - 9, y: cPt.y - 9, width: 18, height: 18))
        }

        drawText(
            item.0,
            in: ctx,
            x: mainX + 64,
            baselineTopY: rowTop + 26,
            font: makeFont(size: 15.5, weight: .semibold),
            color: item.2 ? nsColor(0.24, 0.38, 0.30) : nsColor(0.11, 0.13, 0.16)
        )
        drawText(
            item.1,
            in: ctx,
            x: mainX + 64,
            baselineTopY: rowTop + 47,
            font: makeFont(size: 13.5, weight: .regular),
            color: item.2 ? nsColor(0.14, 0.52, 0.30) : nsColor(0.45, 0.49, 0.55)
        )
    }

    // Focus highlight during Beat 1
    if t >= 4.5 && t < 7.6 {
        let fadeIn = smoothstep((t - 4.5) / 0.3)
        let fadeOut = t > 7.2 ? 1.0 - smoothstep((t - 7.2) / 0.35) : 1.0
        let targetRect = t < 6.1 ? memCardRect : topRect(mainX + 16, inboxTop + 50, mainW - 32, 60)
        let lbl = t < 6.1 ? "Reading Maya's Memory" : "Pinned brief to Inbox"
        drawFocusHighlight(in: ctx, rect: targetRect, radius: 14, label: lbl, labelAbove: true, alignRight: true, alpha: CGFloat(fadeIn * fadeOut))
    }
}

// MARK: - Window 2: Mail (Sam Rivera) — Right Top

func drawMailWindow(in ctx: CGContext, t: Double, active: Bool) {
    let winX: CGFloat = 1068
    let winTopY: CGFloat = 148
    let winW: CGFloat = 776
    let winH: CGFloat = 376
    let winRect = topRect(winX, winTopY, winW, winH)

    drawWindowFrame(in: ctx, rect: winRect, title: "Mail  ·  Sam Rivera  ·  Q4 budget", active: active, topY: winTopY)

    // Incoming message bubble
    let inRect = topRect(winX + 26, winTopY + 68, 540, 84)
    fillRoundedRect(in: ctx, rect: inRect, radius: 16, fill: rgba(0.945, 0.950, 0.958))
    drawText("Sam Rivera  ·  9:18 AM", in: ctx, x: winX + 44, baselineTopY: winTopY + 93, font: makeFont(size: 13, weight: .semibold), color: nsColor(0.42, 0.46, 0.52))
    drawText("Quick check: does the revised Q4 budget look good", in: ctx, x: winX + 44, baselineTopY: winTopY + 117, font: makeFont(size: 15.5, weight: .regular), color: nsColor(0.12, 0.14, 0.18))
    drawText("before finance locks numbers this afternoon?", in: ctx, x: winX + 44, baselineTopY: winTopY + 139, font: makeFont(size: 15.5, weight: .regular), color: nsColor(0.12, 0.14, 0.18))

    let fullReply = "Looks good, Sam. Signing off right after my 11:00 call."
    let sent = t >= 11.75

    if sent {
        let pop = CGFloat(easeOutCubic((t - 11.75) / 0.35))
        ctx.saveGState()
        ctx.setAlpha(pop)
        let outRect = topRect(winX + winW - 554, winTopY + 170, 528, 72)
        fillRoundedRect(in: ctx, rect: outRect, radius: 16, fill: rgba(0.145, 0.44, 0.94))
        drawText("Looks good, Sam. Signing off right after", in: ctx, x: outRect.minX + 18, baselineTopY: winTopY + 199, font: makeFont(size: 15.5, weight: .medium), color: nsColor(1, 1, 1))
        drawText("my 11:00 call.", in: ctx, x: outRect.minX + 18, baselineTopY: winTopY + 223, font: makeFont(size: 15.5, weight: .medium), color: nsColor(1, 1, 1))
        drawText("Sent · Approved by you", in: ctx, x: winX + winW - 28, baselineTopY: winTopY + 262, font: makeFont(size: 13, weight: .semibold), color: nsColor(0.12, 0.56, 0.32), align: .right)
        ctx.restoreGState()
    }

    // Composer input + Send button
    let inputRect = topRect(winX + 26, winTopY + 300, winW - 148, 50)
    fillRoundedRect(in: ctx, rect: inputRect, radius: 25, fill: rgba(0.975, 0.976, 0.980), stroke: rgba(0.10, 0.12, 0.15, 0.12))

    let typedText: String
    if sent || t < 8.4 {
        typedText = ""
    } else {
        let p = clamp((t - 8.4) / 1.75, 0, 1)
        let chars = Int((Double(fullReply.count) * p).rounded())
        typedText = String(fullReply.prefix(chars))
    }

    if typedText.isEmpty {
        drawText("Reply to Sam...", in: ctx, x: winX + 48, baselineTopY: winTopY + 331, font: makeFont(size: 15.5, weight: .regular), color: nsColor(0.56, 0.60, 0.66))
    } else {
        let tw = drawText(typedText, in: ctx, x: winX + 46, baselineTopY: winTopY + 331, font: makeFont(size: 15, weight: .regular), color: nsColor(0.11, 0.13, 0.16))
        if t < 10.2 && Int(t * 4) % 2 == 0 {
            ctx.setFillColor(rgba(0.95, 0.48, 0.12))
            ctx.fill(topRect(winX + 48 + tw, winTopY + 314, 2.2, 22))
        }
    }

    // Send button
    let sendRect = topRect(winX + winW - 108, winTopY + 300, 82, 50)
    let sendActive = !typedText.isEmpty
    fillRoundedRect(in: ctx, rect: sendRect, radius: 25, fill: sendActive ? rgba(0.145, 0.44, 0.94) : rgba(0.86, 0.88, 0.91))
    drawText("Send", in: ctx, x: sendRect.midX, baselineTopY: winTopY + 331, font: makeFont(size: 15, weight: .semibold), color: sendActive ? nsColor(1, 1, 1) : nsColor(0.50, 0.54, 0.60), align: .center)

    // Focus highlights during Beat 2
    if t >= 8.3 && t < 10.25 {
        let a = smoothstep((t - 8.3) / 0.25)
        drawFocusHighlight(in: ctx, rect: inputRect, radius: 25, label: "Drafting reply to Sam", labelAbove: true, alpha: CGFloat(a))
    } else if t >= 10.25 && t < 11.75 {
        let a = smoothstep((t - 10.25) / 0.25)
        drawFocusHighlight(in: ctx, rect: sendRect, radius: 25, label: "Waiting for your yes", labelAbove: true, alignRight: true, alpha: CGFloat(a))
    }
}

// MARK: - Window 3: Terminal (Claude Code) — Right Bottom

func drawTerminalWindow(in ctx: CGContext, t: Double, active: Bool) {
    let winX: CGFloat = 1068
    let winTopY: CGFloat = 618
    let winW: CGFloat = 776
    let winH: CGFloat = 314
    let winRect = topRect(winX, winTopY, winW, winH)

    drawWindowFrame(in: ctx, rect: winRect, title: "Terminal  ·  Claude Code (demo-app)", active: active, dark: true, topY: winTopY)

    let mono = makeFont(size: 15, weight: .regular, mono: true)
    let monoBold = makeFont(size: 15, weight: .semibold, mono: true)

    let x = winX + 26
    drawText("> fix the flaky login test", in: ctx, x: x, baselineTopY: winTopY + 82, font: monoBold, color: nsColor(0.95, 0.97, 1.0))
    drawText("● Read src/auth/session.ts", in: ctx, x: x, baselineTopY: winTopY + 114, font: mono, color: nsColor(0.62, 0.68, 0.78))
    drawText("● Edited src/auth/login.ts (+4 -2)", in: ctx, x: x, baselineTopY: winTopY + 142, font: mono, color: nsColor(0.62, 0.68, 0.78))

    let cmdBox = topRect(x - 6, winTopY + 166, winW - 44, 46)
    let approved = t >= 16.45
    let finished = t >= 17.55

    fillRoundedRect(
        in: ctx,
        rect: cmdBox,
        radius: 10,
        fill: approved ? rgba(0.14, 0.42, 0.26, 0.24) : rgba(0.95, 0.56, 0.14, 0.16),
        stroke: approved ? rgba(0.24, 0.78, 0.46, 0.40) : rgba(0.96, 0.62, 0.18, 0.45)
    )
    drawText(
        "$ npm test -- login",
        in: ctx,
        x: x + 10,
        baselineTopY: winTopY + 195,
        font: monoBold,
        color: approved ? nsColor(0.45, 0.92, 0.62) : nsColor(1.0, 0.82, 0.46)
    )
    let statusTag = finished ? "PASSED" : approved ? "RUNNING…" : "WAITING FOR APPROVAL"
    drawText(
        statusTag,
        in: ctx,
        x: winX + winW - 36,
        baselineTopY: winTopY + 194,
        font: makeFont(size: 12, weight: .bold, mono: true),
        color: finished ? nsColor(0.38, 0.90, 0.56) : approved ? nsColor(0.55, 0.82, 1.0) : nsColor(1.0, 0.74, 0.34),
        align: .right
    )

    if approved && !finished {
        let dots = String(repeating: ".", count: (Int(t * 5) % 3) + 1)
        drawText("Running 24 specs in src/auth/login.test.ts\(dots)", in: ctx, x: x, baselineTopY: winTopY + 246, font: mono, color: nsColor(0.66, 0.74, 0.86))
    } else if finished {
        let a = CGFloat(smoothstep((t - 17.55) / 0.25))
        ctx.saveGState()
        ctx.setAlpha(a)
        drawText("✓ 24 passed, 0 failed (2.1s)", in: ctx, x: x, baselineTopY: winTopY + 246, font: monoBold, color: nsColor(0.36, 0.88, 0.56))
        drawText("Done. login() now awaits refreshToken() cleanly.", in: ctx, x: x, baselineTopY: winTopY + 276, font: mono, color: nsColor(0.86, 0.90, 0.95))
        ctx.restoreGState()
    } else {
        drawText("Paused by ironpet until you Allow or Deny.", in: ctx, x: x, baselineTopY: winTopY + 246, font: mono, color: nsColor(0.54, 0.60, 0.70))
    }

    // Focus highlight during Beat 3
    if t >= 13.4 && t < 16.45 {
        let a = smoothstep((t - 13.4) / 0.30)
        drawFocusHighlight(in: ctx, rect: cmdBox, radius: 10, label: "Waiting for approval", labelAbove: true, alignRight: true, alpha: CGFloat(a))
    }
}

// MARK: - Bottom-Right Live HUD Status Card

func drawHUD(in ctx: CGContext, t: Double) {
    guard t >= 1.6 && t < 22.8 else { return }

    let enterAlpha = smoothstep((t - 1.6) / 0.35)
    let exitAlpha = t > 22.2 ? 1.0 - smoothstep((t - 22.2) / 0.55) : 1.0
    let alpha = CGFloat(enterAlpha * exitAlpha)
    guard alpha > 0.01 else { return }

    let slideY = CGFloat(1.0 - easeOutCubic((t - 1.6) / 0.45)) * 18.0

    let isApprovalMail = t >= 10.1 && t < 11.95
    let isApprovalCmd = t >= 13.2 && t < 16.65
    let isDone = t >= 18.8

    let cardW: CGFloat = 468
    let cardH: CGFloat = (isApprovalMail || isApprovalCmd) ? 142 : (isDone ? 104 : 108)
    let cardX: CGFloat = 1280
    let cardTopY: CGFloat = CGFloat(H) - cardH - 22 + slideY
    let cardRect = topRect(cardX, cardTopY, cardW, cardH)

    ctx.saveGState()
    ctx.setAlpha(alpha)

    fillRoundedRect(
        in: ctx,
        rect: cardRect,
        radius: 20,
        fill: rgba(1.0, 1.0, 1.0, 0.96),
        stroke: rgba(0.10, 0.12, 0.15, 0.10),
        lineWidth: 1.2,
        shadow: (CGSize(width: 0, height: -12), 32, rgba(0.05, 0.11, 0.12, 0.24))
    )

    // Left badge circle
    let badgeCenter = topPoint(cardX + 38, cardTopY + 42)
    let badgeBg: CGColor = isDone
        ? rgba(0.10, 0.64, 0.36)
        : (isApprovalMail || isApprovalCmd)
            ? rgba(0.92, 0.50, 0.10)
            : rgba(0.11, 0.13, 0.17)
    ctx.setFillColor(badgeBg)
    ctx.fillEllipse(in: CGRect(x: badgeCenter.x - 19, y: badgeCenter.y - 19, width: 38, height: 38))

    if isDone {
        ctx.saveGState()
        ctx.setStrokeColor(rgba(1, 1, 1))
        ctx.setLineWidth(3.0); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: badgeCenter.x - 7, y: badgeCenter.y - 0.5))
        ctx.addLine(to: CGPoint(x: badgeCenter.x - 2, y: badgeCenter.y - 6))
        ctx.addLine(to: CGPoint(x: badgeCenter.x + 8, y: badgeCenter.y + 5.5))
        ctx.strokePath()
        ctx.restoreGState()
    } else {
        drawPawIcon(in: ctx, center: badgeCenter, scale: 1.15, color: rgba(1, 1, 1, 0.95))
    }

    let titleFont = makeFont(size: 16.5, weight: .bold)
    let subFont = makeFont(size: 14, weight: .regular)
    let ink = nsColor(0.10, 0.12, 0.15)
    let muted = nsColor(0.42, 0.46, 0.52)

    if t < 4.2 {
        // Listening state with live waveform
        drawText("Listening", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 34, font: titleFont, color: ink)
        let prompt = "Prep Maya's call, reply to Sam, check Claude"
        let p = clamp((t - 1.9) / 1.7, 0, 1)
        let shown = String(prompt.prefix(Int(Double(prompt.count) * p)))
        drawText(shown, in: ctx, x: cardX + 70, baselineTopY: cardTopY + 58, font: subFont, color: muted)

        // Live audio waveform bars on right
        for i in 0..<7 {
            let phase = t * 11.0 + Double(i) * 0.9
            let bh = CGFloat(6.0 + abs(sin(phase)) * 18.0)
            let bx = cardX + cardW - 92 + CGFloat(i) * 9
            fillRoundedRect(in: ctx, rect: topRect(bx, cardTopY + 34 - bh / 2.0, 4.5, bh), radius: 2.2, fill: rgba(0.95, 0.48, 0.12))
        }
        drawText("Local on Mac · Always asks first", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 86, font: makeFont(size: 12.5, weight: .medium), color: nsColor(0.54, 0.58, 0.64))
    } else if t < 7.8 {
        drawText("Prepping Maya's 11:00 brief", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 36, font: titleFont, color: ink)
        drawText("Reading local Memory & Tue Design Review", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 60, font: subFont, color: muted)
        let prog = clamp((t - 4.2) / 3.4, 0, 1)
        fillRoundedRect(in: ctx, rect: topRect(cardX + 70, cardTopY + 78, cardW - 96, 5), radius: 2.5, fill: rgba(0.10, 0.12, 0.15, 0.08))
        fillRoundedRect(in: ctx, rect: topRect(cardX + 70, cardTopY + 78, (cardW - 96) * CGFloat(prog), 5), radius: 2.5, fill: rgba(0.145, 0.388, 0.922))
    } else if t < 10.1 {
        drawText("Drafting reply to Sam Rivera", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 36, font: titleFont, color: ink)
        drawText("Will ask before sending anything", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 60, font: subFont, color: muted)
        let prog = clamp((t - 7.8) / 2.2, 0, 1)
        fillRoundedRect(in: ctx, rect: topRect(cardX + 70, cardTopY + 78, cardW - 96, 5), radius: 2.5, fill: rgba(0.10, 0.12, 0.15, 0.08))
        fillRoundedRect(in: ctx, rect: topRect(cardX + 70, cardTopY + 78, (cardW - 96) * CGFloat(prog), 5), radius: 2.5, fill: rgba(0.95, 0.48, 0.12))
    } else if isApprovalMail {
        drawText("Send this reply to Sam?", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 34, font: titleFont, color: ink)
        drawText("\"Looks good, Sam. Signing off right after 11:00.\"", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 57, font: subFont, color: muted)

        let pressed = t >= 11.55
        let yesRect = topRect(cardX + 20, cardTopY + 82, 208, 40)
        let noRect = topRect(cardX + 240, cardTopY + 82, 208, 40)
        fillRoundedRect(in: ctx, rect: yesRect, radius: 12, fill: pressed ? rgba(0.11, 0.64, 0.36) : rgba(0.10, 0.12, 0.16))
        drawText(pressed ? "Sending…" : "Yes, send  ⌘↩", in: ctx, x: yesRect.midX, baselineTopY: cardTopY + 108, font: makeFont(size: 14.5, weight: .semibold), color: nsColor(1, 1, 1), align: .center)
        fillRoundedRect(in: ctx, rect: noRect, radius: 12, fill: rgba(0.94, 0.945, 0.955))
        drawText("No  Esc", in: ctx, x: noRect.midX, baselineTopY: cardTopY + 108, font: makeFont(size: 14.5, weight: .semibold), color: nsColor(0.28, 0.32, 0.38), align: .center)
    } else if t < 13.2 {
        drawText("Checking Claude Code · demo-app", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 36, font: titleFont, color: ink)
        drawText("1 agent waiting for command approval", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 60, font: subFont, color: muted)
    } else if isApprovalCmd {
        drawText("Claude Code wants to run", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 34, font: titleFont, color: ink)
        drawText("npm test -- login", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 58, font: makeFont(size: 14, weight: .semibold, mono: true), color: nsColor(0.145, 0.388, 0.922))

        let pressed = t >= 16.30
        let allowRect = topRect(cardX + 20, cardTopY + 82, 208, 40)
        let denyRect = topRect(cardX + 240, cardTopY + 82, 208, 40)
        fillRoundedRect(in: ctx, rect: allowRect, radius: 12, fill: pressed ? rgba(0.11, 0.64, 0.36) : rgba(0.145, 0.388, 0.922))
        drawText(pressed ? "Allowed ✓" : "Allow  ⌘↩", in: ctx, x: allowRect.midX, baselineTopY: cardTopY + 108, font: makeFont(size: 14.5, weight: .semibold), color: nsColor(1, 1, 1), align: .center)
        fillRoundedRect(in: ctx, rect: denyRect, radius: 12, fill: rgba(0.94, 0.945, 0.955))
        drawText("Deny  Esc", in: ctx, x: denyRect.midX, baselineTopY: cardTopY + 108, font: makeFont(size: 14.5, weight: .semibold), color: nsColor(0.28, 0.32, 0.38), align: .center)
    } else if t < 18.8 {
        drawText(t >= 17.55 ? "24 tests passed in 2.1s" : "Running npm test -- login…", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 36, font: titleFont, color: ink)
        drawText(t >= 17.55 ? "Flaky login test fixed cleanly" : "Approved by you · watching output", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 60, font: subFont, color: muted)
    } else {
        drawText("All caught up.", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 36, font: titleFont, color: ink)
        drawText("Maya's brief ready · Sam replied · 24 tests passed", in: ctx, x: cardX + 70, baselineTopY: cardTopY + 60, font: subFont, color: muted)
        let rem = 1.0 - clamp((t - 18.8) / 3.4, 0, 1)
        fillRoundedRect(in: ctx, rect: topRect(cardX + 70, cardTopY + 78, cardW - 96, 4.5), radius: 2.2, fill: rgba(0.10, 0.12, 0.15, 0.08))
        fillRoundedRect(in: ctx, rect: topRect(cardX + 70, cardTopY + 78, (cardW - 96) * CGFloat(rem), 4.5), radius: 2.2, fill: rgba(0.11, 0.64, 0.36))
    }

    ctx.restoreGState()
}

// MARK: - Ghost Choreography (Hopping Between Desktop Home & Active Windows)

struct GhostPose {
    let x: CGFloat       // center X
    let bottomTopY: CGFloat // feet top-down Y
    let anim: AnimRow
    let awayFromHome: Bool
    let celebrateAlpha: CGFloat
}

func ghostPose(at t: Double) -> GhostPose {
    // Home spot: bottom-right beside HUD
    let home = (x: CGFloat(1822), y: CGFloat(1164))
    // Perched on ironpet window top edge
    let onIronPet = (x: CGFloat(540), y: CGFloat(158))
    // Perched on Mail window top edge
    let onMail = (x: CGFloat(1456), y: CGFloat(158))
    // Perched on Terminal window top edge
    let onTerm = (x: CGFloat(1456), y: CGFloat(628))

    func hop(from a: (x: CGFloat, y: CGFloat), to b: (x: CGFloat, y: CGFloat), start: Double, dur: Double, arcHeight: CGFloat) -> (CGFloat, CGFloat, AnimRow) {
        let p = easeInOutCubic((t - start) / dur)
        let x = a.x + (b.x - a.x) * CGFloat(p)
        let linearY = a.y + (b.y - a.y) * CGFloat(p)
        let arc = sin(p * .pi) * Double(arcHeight)
        let anim = b.x < a.x ? GhostRows.runLeft : GhostRows.runRight
        return (x, linearY - CGFloat(arc), anim)
    }

    if t < 1.8 {
        return GhostPose(x: home.x, bottomTopY: home.y, anim: GhostRows.idle, awayFromHome: false, celebrateAlpha: 0)
    } else if t < 4.1 {
        return GhostPose(x: home.x, bottomTopY: home.y, anim: GhostRows.waving, awayFromHome: false, celebrateAlpha: 0)
    } else if t < 4.65 {
        let (x, y, anim) = hop(from: home, to: onIronPet, start: 4.1, dur: 0.55, arcHeight: 160)
        return GhostPose(x: x, bottomTopY: y, anim: anim, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 7.75 {
        return GhostPose(x: onIronPet.x, bottomTopY: onIronPet.y, anim: GhostRows.working, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 8.25 {
        let (x, y, anim) = hop(from: onIronPet, to: onMail, start: 7.75, dur: 0.50, arcHeight: 90)
        return GhostPose(x: x, bottomTopY: y, anim: anim, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 10.2 {
        return GhostPose(x: onMail.x, bottomTopY: onMail.y, anim: GhostRows.working, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 11.75 {
        return GhostPose(x: onMail.x, bottomTopY: onMail.y, anim: GhostRows.waiting, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 12.6 {
        let celeb = CGFloat(sin(clamp((t - 11.75) / 0.85, 0, 1) * .pi))
        return GhostPose(x: onMail.x, bottomTopY: onMail.y, anim: GhostRows.jumping, awayFromHome: true, celebrateAlpha: celeb)
    } else if t < 13.15 {
        let (x, y, anim) = hop(from: onMail, to: onTerm, start: 12.6, dur: 0.55, arcHeight: 75)
        return GhostPose(x: x, bottomTopY: y, anim: anim, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 16.45 {
        return GhostPose(x: onTerm.x, bottomTopY: onTerm.y, anim: GhostRows.waiting, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 17.55 {
        return GhostPose(x: onTerm.x, bottomTopY: onTerm.y, anim: GhostRows.working, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 18.6 {
        let celeb = CGFloat(sin(clamp((t - 17.55) / 1.05, 0, 1) * .pi))
        return GhostPose(x: onTerm.x, bottomTopY: onTerm.y, anim: GhostRows.jumping, awayFromHome: true, celebrateAlpha: celeb)
    } else if t < 19.25 {
        let (x, y, anim) = hop(from: onTerm, to: home, start: 18.6, dur: 0.65, arcHeight: 130)
        return GhostPose(x: x, bottomTopY: y, anim: anim, awayFromHome: true, celebrateAlpha: 0)
    } else if t < 21.6 {
        return GhostPose(x: home.x, bottomTopY: home.y, anim: GhostRows.waving, awayFromHome: false, celebrateAlpha: 0)
    } else {
        return GhostPose(x: home.x, bottomTopY: home.y, anim: GhostRows.idle, awayFromHome: false, celebrateAlpha: 0)
    }
}

func drawHomeMarker(in ctx: CGContext, visible: Bool) {
    guard visible else { return }
    let homePt = topPoint(1822, 1138)
    ctx.saveGState()
    ctx.setStrokeColor(rgba(1, 1, 1, 0.55))
    ctx.setLineWidth(2.0)
    ctx.setLineDash(phase: 0, lengths: [6, 5])
    ctx.strokeEllipse(in: CGRect(x: homePt.x - 42, y: homePt.y - 16, width: 84, height: 22))
    ctx.restoreGState()
    drawPawIcon(in: ctx, center: CGPoint(x: homePt.x, y: homePt.y + 18), scale: 1.5, color: rgba(1, 1, 1, 0.85))
}

func drawGhost(in ctx: CGContext, atlas: SpriteAtlas, pose: GhostPose, t: Double) {
    let sprite = atlas.frame(for: pose.anim, time: t)
    let drawW: CGFloat = 128
    let drawH: CGFloat = 138
    let rect = topRect(pose.x - drawW / 2.0, pose.bottomTopY - drawH, drawW, drawH)

    // Subtle celebration paw/sparkle burst when a task finishes
    if pose.celebrateAlpha > 0.02 {
        ctx.saveGState()
        ctx.setAlpha(pose.celebrateAlpha)
        let burst = topPoint(pose.x - 74, pose.bottomTopY - 108)
        let glow = [rgba(0.99, 0.72, 0.22, 0.55), rgba(0.99, 0.72, 0.22, 0.0)] as CFArray
        if let g = CGGradient(colorsSpace: cs, colors: glow, locations: [0, 1]) {
            ctx.drawRadialGradient(g, startCenter: burst, startRadius: 4, endCenter: burst, endRadius: 42, options: [])
        }
        drawPawIcon(in: ctx, center: burst, scale: 2.0, color: rgba(0.95, 0.52, 0.12))
        ctx.restoreGState()
    }

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: rgba(0.06, 0.10, 0.14, 0.26))
    ctx.draw(sprite, in: rect)
    ctx.restoreGState()
}

// MARK: - Full Frame Composition

func renderFrame(in ctx: CGContext, wallpaper: CGImage, atlas: SpriteAtlas, t: Double) {
    ctx.draw(wallpaper, in: CGRect(x: 0, y: 0, width: W, height: H))

    let activeApp: String
    if t >= 7.8 && t < 12.6 {
        activeApp = "Mail"
    } else if t >= 12.6 && t < 18.8 {
        activeApp = "Terminal"
    } else {
        activeApp = "ironpet"
    }

    drawMenuBar(in: ctx, activeApp: activeApp)
    drawIronPetWindow(in: ctx, t: t, active: activeApp == "ironpet")
    drawMailWindow(in: ctx, t: t, active: activeApp == "Mail")
    drawTerminalWindow(in: ctx, t: t, active: activeApp == "Terminal")

    drawDock(in: ctx)
    drawStationaryCursor(in: ctx, x: 996, topY: 1054)

    let pose = ghostPose(at: t)
    drawHomeMarker(in: ctx, visible: pose.awayFromHome)
    drawHUD(in: ctx, t: t)
    drawGhost(in: ctx, atlas: atlas, pose: pose, t: t)
}

func writeJPEG(_ image: CGImage, to url: URL, quality: CGFloat = 0.92) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
        fatalError("Failed to create JPEG destination")
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(dest)
}

func makePixelBuffer(from ctx: CGContext, pool: CVPixelBufferPool) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let dst = CVPixelBufferGetBaseAddress(buffer), let src = ctx.data else { return nil }
    let dstStride = CVPixelBufferGetBytesPerRow(buffer)
    let srcStride = ctx.bytesPerRow
    let copyBytes = min(dstStride, srcStride)
    for row in 0..<H {
        memcpy(dst.advanced(by: row * dstStride), src.advanced(by: row * srcStride), copyBytes)
    }
    return buffer
}

// MARK: - Main

guard CommandLine.arguments.count == 4 else {
    fputs("usage: make_hero_preview <repoRoot> <output.mp4> <poster.jpg>\n", stderr)
    exit(1)
}

let repoRoot = CommandLine.arguments[1]
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
let posterURL = URL(fileURLWithPath: CommandLine.arguments[3])

let atlas = SpriteAtlas(path: "\(repoRoot)/web/public/pet/ghost.webp")
let wallpaper = renderWallpaper()
let ctx = createContext(width: W, height: H)

// Render poster at t = 14.8s (all 3 windows alive, Maya's brief done, Sam's reply sent, Ghost perched on Terminal asking Allow/Deny!)
renderFrame(in: ctx, wallpaper: wallpaper, atlas: atlas, t: 14.8)
if let posterImg = ctx.makeImage() {
    writeJPEG(posterImg, to: posterURL, quality: 0.92)
    print("Wrote poster: \(posterURL.path)")
}

// Encode 60fps H.264 MP4
let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-hero-\(UUID().uuidString).mp4")
try? FileManager.default.removeItem(at: tempURL)

let writer = try AVAssetWriter(outputURL: tempURL, fileType: .mp4)
let videoSettings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: W,
    AVVideoHeightKey: H,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 3_500_000,
        AVVideoMaxKeyFrameIntervalKey: FPS * 2,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoAllowFrameReorderingKey: true,
    ],
]
let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
input.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: input,
    sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: W,
        kCVPixelBufferHeightKey as String: H,
    ]
)
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

guard let pool = adaptor.pixelBufferPool else { fatalError("Missing pixelBufferPool") }
print("Rendering \(TOTAL_FRAMES) frames (1920x1200 @ \(FPS)fps, \(DURATION)s)...")

for f in 0..<TOTAL_FRAMES {
    let t = Double(f) / Double(FPS)
    while !input.isReadyForMoreMediaData {
        Thread.sleep(forTimeInterval: 0.002)
    }
    autoreleasepool {
        renderFrame(in: ctx, wallpaper: wallpaper, atlas: atlas, t: t)
        if let pb = makePixelBuffer(from: ctx, pool: pool) {
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: CMTimeScale(FPS)))
        }
    }
    if f % (FPS * 4) == 0 {
        print(String(format: "  %d/%d (%.0f%%)", f, TOTAL_FRAMES, Double(f) / Double(TOTAL_FRAMES) * 100.0))
    }
}

input.markAsFinished()
let writeSem = DispatchSemaphore(value: 0)
writer.finishWriting { writeSem.signal() }
writeSem.wait()
if writer.status != .completed {
    fatalError("AVAssetWriter failed: \(writer.error?.localizedDescription ?? "")")
}

// Fast-start MP4 export for instant web streaming
let asset = AVURLAsset(url: tempURL)
try? FileManager.default.removeItem(at: outputURL)
guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
    fatalError("Failed to create AVAssetExportSession")
}
exporter.outputURL = outputURL
exporter.outputFileType = .mp4
exporter.shouldOptimizeForNetworkUse = true
let expSem = DispatchSemaphore(value: 0)
exporter.exportAsynchronously { expSem.signal() }
expSem.wait()
try? FileManager.default.removeItem(at: tempURL)

if exporter.status != .completed {
    fatalError("Export failed: \(exporter.error?.localizedDescription ?? "")")
}
print("Wrote hero preview video: \(outputURL.path)")
