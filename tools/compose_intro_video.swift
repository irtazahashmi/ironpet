import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Foundation

// Composes web/public/videos/intro.mp4, intro.jpg, intro.vtt, and optional stage-backdrop.jpg
// in an editorial light-mode paper-collage studio style from the app's real demo clips
// and pre-generated per-scene voiceover audio files.
//
// Usage:
//   swift tools/compose_intro_video.swift <manifest.json> <output.mp4> <poster.jpg> <captions.vtt> [stage-backdrop.jpg]

struct Manifest: Decodable {
    let width: Int
    let height: Int
    let fps: Int
    let repoRoot: String
    let scenes: [SceneSpec]
}

struct SceneSpec: Decodable {
    let id: String
    let badge: String
    let headline: String?
    let subline: String?
    let caption: String
    let audioPath: String
    let clips: [String]
    let leadIn: Double
    let tailOut: Double
    let isOutro: Bool?
}

struct LoadedClip {
    let asset: AVURLAsset
    let duration: Double
    let generator: AVAssetImageGenerator
}

struct PreparedScene {
    let spec: SceneSpec
    let audioAsset: AVURLAsset
    let audioDuration: Double
    let startTime: Double
    let totalDuration: Double
    let clips: [LoadedClip]
}

// MARK: - Palette (matches web/src/app/globals.css light mode)

enum Palette {
    static let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    // Warm snow paper (#FAF9F7) — melts seamlessly into the website surface
    static let pageSurface = CGColor(colorSpace: cs, components: [0.9804, 0.9765, 0.9686, 1.0])!
    static let pureWhite = CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!
    // Matches PetScene.lightSolidBackdrop (#F1F4F8)
    static let petSurface = CGColor(colorSpace: cs, components: [0.945, 0.955, 0.973, 1.0])!
    // Ink (#1C2026) & muted (#5A616D)
    static let ink = NSColor(srgbRed: 0.110, green: 0.125, blue: 0.149, alpha: 1.0)
    static let muted = NSColor(srgbRed: 0.353, green: 0.380, blue: 0.427, alpha: 1.0)
    // macOS blue accent (#2563EB)
    static let accentBlue = CGColor(colorSpace: cs, components: [0.145, 0.388, 0.922, 1.0])!
    static let line = CGColor(colorSpace: cs, components: [0.894, 0.882, 0.859, 1.0])!
}

// MARK: - Deterministic PRNG for organic torn paper edges & fine paper grain

struct SeededRNG {
    var state: UInt64
    init(seed: UInt64) { self.state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func nextUInt64() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextUnit() -> CGFloat {
        CGFloat(nextUInt64() >> 11) / CGFloat(1 << 53)
    }
    mutating func nextSigned() -> CGFloat {
        nextUnit() * 2.0 - 1.0
    }
}

func die(_ msg: String) -> Never {
    fputs("error: \(msg)\n", stderr)
    exit(1)
}

func formatVTTTime(_ seconds: Double) -> String {
    let totalMs = max(0, Int((seconds * 1000.0).rounded()))
    let ms = totalMs % 1000
    let totalSec = totalMs / 1000
    let sec = totalSec % 60
    let min = (totalSec / 60) % 60
    let hr = totalSec / 3600
    return String(format: "%02d:%02d:%02d.%03d", hr, min, sec, ms)
}

func loadCGImage(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func smoothstep(_ t: Double) -> Double {
    let x = max(0.0, min(1.0, t))
    return x * x * (3.0 - 2.0 * x)
}

func createContext(width: Int, height: Int) -> CGContext {
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: Palette.cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else {
        die("failed to create CGContext")
    }
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func makeFont(size: CGFloat, weight: NSFont.Weight, rounded: Bool = true) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    if rounded, let desc = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: desc, size: size) {
        return f
    }
    return base
}

func drawText(
    _ string: String,
    in ctx: CGContext,
    at point: CGPoint,
    font: NSFont,
    color: NSColor,
    alignment: NSTextAlignment = .left,
    kern: CGFloat = 0
) -> CGSize {
    var attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
    ]
    if kern != 0 {
        attrs[.kern] = kern
    }
    let attrStr = NSAttributedString(string: string, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrStr)
    let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
    let drawX: CGFloat
    switch alignment {
    case .center: drawX = point.x - bounds.width / 2.0
    case .right: drawX = point.x - bounds.width
    default: drawX = point.x
    }
    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: drawX, y: point.y)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
    return bounds.size
}

// MARK: - Editorial Torn-Paper & Architectural Cutting-Mat Studio Collage

func makeTornRectPath(rect: CGRect, seed: UInt64, roughness: CGFloat = 3.2, step: CGFloat = 9.0) -> CGPath {
    var rng = SeededRNG(seed: seed)
    let path = CGMutablePath()

    func jitteredEdge(from p0: CGPoint, to p1: CGPoint, normal: CGPoint, startMove: Bool) {
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        let len = hypot(dx, dy)
        let steps = max(4, Int(len / step))
        var drift: CGFloat = 0
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            // Taper roughness slightly right at corners
            let cornerFade = min(1.0, min(t, 1.0 - t) * 14.0)
            drift = drift * 0.58 + rng.nextSigned() * roughness * 0.65
            let tooth = rng.nextSigned() * roughness * 0.55
            let offset = (drift + tooth) * cornerFade
            let pt = CGPoint(
                x: p0.x + dx * t + normal.x * offset,
                y: p0.y + dy * t + normal.y * offset
            )
            if i == 0 && startMove {
                path.move(to: pt)
            } else if i > 0 {
                path.addLine(to: pt)
            }
        }
    }

    let bl = CGPoint(x: rect.minX, y: rect.minY)
    let br = CGPoint(x: rect.maxX, y: rect.minY)
    let tr = CGPoint(x: rect.maxX, y: rect.maxY)
    let tl = CGPoint(x: rect.minX, y: rect.maxY)

    jitteredEdge(from: bl, to: br, normal: CGPoint(x: 0, y: -1), startMove: true)
    jitteredEdge(from: br, to: tr, normal: CGPoint(x: 1, y: 0), startMove: false)
    jitteredEdge(from: tr, to: tl, normal: CGPoint(x: 0, y: 1), startMove: false)
    jitteredEdge(from: tl, to: bl, normal: CGPoint(x: -1, y: 0), startMove: false)
    path.closeSubpath()
    return path
}

enum PaperPattern {
    case graphBlue
    case dotGrid(holesOnLeft: Bool)
    case plainCotton
    case draftingArc
}

func drawPaperSheet(
    in ctx: CGContext,
    rect: CGRect,
    angleDegrees: CGFloat,
    baseColor: (CGFloat, CGFloat, CGFloat),
    pattern: PaperPattern,
    seed: UInt64
) {
    let cs = Palette.cs
    ctx.saveGState()
    ctx.translateBy(x: rect.midX, y: rect.midY)
    ctx.rotate(by: angleDegrees * .pi / 180.0)
    let localRect = CGRect(x: -rect.width / 2.0, y: -rect.height / 2.0, width: rect.width, height: rect.height)
    let torn = makeTornRectPath(rect: localRect, seed: seed, roughness: 3.6, step: 8.5)

    // Layered directional drop shadow so each sheet feels physically stacked
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -8),
        blur: 24,
        color: CGColor(colorSpace: cs, components: [0.06, 0.08, 0.11, 0.28])!
    )
    ctx.addPath(torn)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [baseColor.0, baseColor.1, baseColor.2, 1.0])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to torn sheet silhouette
    ctx.saveGState()
    ctx.addPath(torn)
    ctx.clip()

    // Subtle paper tonal variation across the sheet
    let lightTone = CGColor(colorSpace: cs, components: [min(1, baseColor.0 + 0.025), min(1, baseColor.1 + 0.025), min(1, baseColor.2 + 0.022), 1.0])!
    let warmTone = CGColor(colorSpace: cs, components: [max(0, baseColor.0 - 0.032), max(0, baseColor.1 - 0.030), max(0, baseColor.2 - 0.028), 1.0])!
    if let grad = CGGradient(colorsSpace: cs, colors: [lightTone, warmTone] as CFArray, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: localRect.minX, y: localRect.maxY), end: CGPoint(x: localRect.maxX, y: localRect.minY), options: [])
    }

    // Fine organic fiber speckles
    var rng = SeededRNG(seed: seed ^ 0x51A7F00D)
    let speckleCount = Int((localRect.width * localRect.height) / 1400.0)
    for _ in 0..<speckleCount {
        let sx = localRect.minX + rng.nextUnit() * localRect.width
        let sy = localRect.minY + rng.nextUnit() * localRect.height
        let dark = rng.nextUnit() > 0.45
        let a = 0.018 + rng.nextUnit() * 0.028
        ctx.setFillColor(CGColor(colorSpace: cs, components: dark ? [0.22, 0.24, 0.28, a] : [1, 1, 1, a * 1.4])!)
        let sz = 1.0 + rng.nextUnit() * 1.6
        ctx.fill(CGRect(x: sx, y: sy, width: sz, height: sz))
    }

    // Printed stationery pattern
    switch pattern {
    case .graphBlue:
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.43, 0.59, 0.80, 0.24])!)
        ctx.setLineWidth(1.0)
        let sp: CGFloat = 24
        var x = localRect.minX + 14
        while x < localRect.maxX {
            ctx.move(to: CGPoint(x: x, y: localRect.minY))
            ctx.addLine(to: CGPoint(x: x, y: localRect.maxY))
            x += sp
        }
        var y = localRect.minY + 14
        while y < localRect.maxY {
            ctx.move(to: CGPoint(x: localRect.minX, y: y))
            ctx.addLine(to: CGPoint(x: localRect.maxX, y: y))
            y += sp
        }
        ctx.strokePath()

    case .dotGrid(let holesOnLeft):
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.22, 0.25, 0.30, 0.16])!)
        let sp: CGFloat = 24
        var y = localRect.minY + 18
        while y < localRect.maxY - 10 {
            var x = localRect.minX + 20
            while x < localRect.maxX - 10 {
                ctx.fill(CGRect(x: x - 1.1, y: y - 1.1, width: 2.2, height: 2.2))
                x += sp
            }
            y += sp
        }
        if holesOnLeft {
            // 3 crisp punched binder holes like architectural notebook paper
            let holeX = localRect.minX + 46
            let centerY = localRect.midY + 46
            for i in -1...1 {
                let hy = centerY + CGFloat(i) * 44.0
                let hr = CGRect(x: holeX - 10.5, y: hy - 10.5, width: 21, height: 21)
                ctx.setFillColor(CGColor(colorSpace: cs, components: [0.85, 0.86, 0.88, 0.85])!)
                ctx.fillEllipse(in: hr)
                ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.26, 0.28, 0.33, 0.55])!)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: hr)
            }
        }

    case .plainCotton:
        // Subtle faint dot-grid undertone
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.26, 0.32, 0.45, 0.085])!)
        let sp: CGFloat = 28
        var y = localRect.minY + 18
        while y < localRect.maxY {
            var x = localRect.minX + 18
            while x < localRect.maxX {
                ctx.fill(CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                x += sp
            }
            y += sp
        }

    case .draftingArc:
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.35, 0.34, 0.32, 0.22])!)
        ctx.setLineWidth(1.3)
        ctx.addArc(
            center: CGPoint(x: localRect.maxX - 12, y: localRect.minY + 12),
            radius: min(localRect.width, localRect.height) * 0.72,
            startAngle: .pi * 0.5,
            endAngle: .pi,
            clockwise: false
        )
        ctx.strokePath()
    }

    // Soft bright paper rim along torn edge for tactile paper thickness
    ctx.addPath(torn)
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.55])!)
    ctx.setLineWidth(1.4)
    ctx.strokePath()

    ctx.restoreGState()
    ctx.restoreGState()
}

func renderCollageBackdrop(width: Int, height: Int) -> CGImage {
    let ctx = createContext(width: width, height: height)
    let w = CGFloat(width)
    let h = CGFloat(height)
    let cs = Palette.cs

    // 1. Matte architectural slate cutting mat base
    let matColors = [
        CGColor(colorSpace: cs, components: [0.365, 0.392, 0.431, 1.0])!,
        CGColor(colorSpace: cs, components: [0.322, 0.349, 0.388, 1.0])!,
        CGColor(colorSpace: cs, components: [0.298, 0.325, 0.365, 1.0])!,
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: matColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
    }

    // Subtle matte cutting-mat texture
    var matRng = SeededRNG(seed: 0xC011A6E1)
    for _ in 0..<2400 {
        let x = matRng.nextUnit() * w
        let y = matRng.nextUnit() * h
        let bright = matRng.nextUnit() > 0.5
        ctx.setFillColor(CGColor(colorSpace: cs, components: bright ? [1, 1, 1, 0.025] : [0, 0, 0, 0.035])!)
        ctx.fill(CGRect(x: x, y: y, width: 2, height: 2))
    }

    // Architectural drafting grid lines
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.14])!)
    ctx.setLineWidth(1.2)
    let gridSpacing: CGFloat = 46
    var gx = gridSpacing * 0.5
    while gx < w {
        ctx.move(to: CGPoint(x: gx, y: 0))
        ctx.addLine(to: CGPoint(x: gx, y: h))
        gx += gridSpacing
    }
    var gy = gridSpacing * 0.5
    while gy < h {
        ctx.move(to: CGPoint(x: 0, y: gy))
        ctx.addLine(to: CGPoint(x: w, y: gy))
        gy += gridSpacing
    }
    ctx.strokePath()

    // Corner 45-degree drafting guides (classic cutting mat detail)
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.20])!)
    ctx.setLineWidth(1.5)
    let diag: CGFloat = min(w, h) * 0.24
    ctx.move(to: CGPoint(x: 0, y: h))
    ctx.addLine(to: CGPoint(x: diag, y: h - diag))
    ctx.move(to: CGPoint(x: w, y: h))
    ctx.addLine(to: CGPoint(x: w - diag, y: h - diag))
    ctx.strokePath()
    ctx.restoreGState()

    // 2. Layered hand-torn editorial paper sheets (scaled proportionally to canvas)
    // Sheet A: Back-left tall cool graph paper
    drawPaperSheet(
        in: ctx,
        rect: CGRect(x: w * 0.055, y: h * 0.038, width: w * 0.535, height: h * 0.895),
        angleDegrees: 0.75,
        baseColor: (0.935, 0.949, 0.968),
        pattern: .graphBlue,
        seed: 101
    )

    // Sheet B: Far-right tall cool periwinkle-ice cotton paper (echoes ironpet's ice/blue tint)
    drawPaperSheet(
        in: ctx,
        rect: CGRect(x: w * 0.545, y: h * 0.015, width: w * 0.400, height: h * 0.875),
        angleDegrees: -0.35,
        baseColor: (0.855, 0.884, 0.937),
        pattern: .plainCotton,
        seed: 202
    )

    // Sheet C: Mid-left 3-hole dot-grid notebook sheet
    drawPaperSheet(
        in: ctx,
        rect: CGRect(x: w * 0.095, y: -h * 0.04, width: w * 0.34, height: h * 0.70),
        angleDegrees: -0.45,
        baseColor: (0.953, 0.947, 0.935),
        pattern: .dotGrid(holesOnLeft: true),
        seed: 303
    )

    // Sheet D: Right-lower warm archival cream sheet
    drawPaperSheet(
        in: ctx,
        rect: CGRect(x: w * 0.62, y: -h * 0.04, width: w * 0.275, height: h * 0.54),
        angleDegrees: 0.4,
        baseColor: (0.922, 0.914, 0.898),
        pattern: .dotGrid(holesOnLeft: false),
        seed: 404
    )

    // Sheet E: Far-right foreground stone swatch with subtle drafting arc
    drawPaperSheet(
        in: ctx,
        rect: CGRect(x: w * 0.755, y: -h * 0.04, width: w * 0.165, height: h * 0.42),
        angleDegrees: -0.3,
        baseColor: (0.898, 0.888, 0.872),
        pattern: .draftingArc,
        seed: 505
    )

    // Sheet F: Wide center warm-snow dot-grid sheet framing the floating app card
    drawPaperSheet(
        in: ctx,
        rect: CGRect(x: w * 0.172, y: h * 0.042, width: w * 0.515, height: h * 0.795),
        angleDegrees: -0.25,
        baseColor: (0.961, 0.955, 0.943),
        pattern: .dotGrid(holesOnLeft: false),
        seed: 606
    )

    guard let img = ctx.makeImage() else { die("failed to bake collage backdrop") }
    return img
}

// MARK: - Frame Layout & Rendering

struct StageLayout {
    let width: CGFloat
    let height: CGFloat
    /// Top ~79% rounded collage mat
    let stageRect: CGRect
    let stageRadius: CGFloat = 28
    /// Consistent centered light-mode app card inside the collage
    let cardRect: CGRect
    let cardRadius: CGFloat = 20
    /// Bottom clean branding strip height
    let footerMidY: CGFloat

    init(width: CGFloat, height: CGFloat) {
        self.width = width
        self.height = height
        let marginX: CGFloat = 56
        let topMargin: CGFloat = 40
        let bottomStrip: CGFloat = 184
        self.stageRect = CGRect(
            x: marginX,
            y: bottomStrip,
            width: width - marginX * 2,
            height: height - topMargin - bottomStrip
        )
        // App window sits generously centered inside the collage so torn paper frames all 4 sides
        let cardH: CGFloat = 758
        let cardW: CGFloat = 1068
        self.cardRect = CGRect(
            x: stageRect.midX - cardW / 2.0,
            y: stageRect.midY - cardH / 2.0,
            width: cardW,
            height: cardH
        )
        self.footerMidY = bottomStrip / 2.0
    }
}

func trimmedWindowClip(_ image: CGImage) -> (image: CGImage, isWindow: Bool) {
    // PreviewVideos pads 1560x1120 windows by 96px on each side -> 1752x1312.
    // Crop the exact 96px margin so only the crisp light-mode macOS window remains.
    if image.width == 1752 && image.height == 1312 {
        let cropRect = CGRect(x: 96, y: 96, width: image.width - 192, height: image.height - 192)
        if let cropped = image.cropping(to: cropRect) {
            return (cropped, true)
        }
    }
    return (image, false)
}

func drawFloatingCardBase(in ctx: CGContext, rect: CGRect, radius: CGFloat, fill: CGColor, alpha: CGFloat) {
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.setAlpha(alpha)

    // Ambient soft studio shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -20),
        blur: 50,
        color: CGColor(colorSpace: Palette.cs, components: [0.06, 0.08, 0.12, 0.24])!
    )
    ctx.addPath(path)
    ctx.setFillColor(fill)
    ctx.fillPath()
    ctx.restoreGState()

    // Tight contact shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -4),
        blur: 14,
        color: CGColor(colorSpace: Palette.cs, components: [0.06, 0.08, 0.12, 0.14])!
    )
    ctx.addPath(path)
    ctx.setFillColor(fill)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.restoreGState()
}

func sampleCornerColor(of image: CGImage) -> CGColor {
    var pixel: [UInt8] = [241, 244, 248, 255]
    guard let ctx = CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: Palette.cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return Palette.petSurface
    }
    if let patch = image.cropping(to: CGRect(x: 4, y: 4, width: 1, height: 1)) {
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return CGColor(
            colorSpace: Palette.cs,
            components: [CGFloat(pixel[0]) / 255.0, CGFloat(pixel[1]) / 255.0, CGFloat(pixel[2]) / 255.0, 1.0]
        )!
    }
    return Palette.petSurface
}

func drawClipCard(
    image: CGImage,
    in ctx: CGContext,
    cardRect: CGRect,
    cornerRadius: CGFloat,
    alpha: CGFloat,
    zoom: CGFloat = 1.0
) {
    let (source, isWindow) = trimmedWindowClip(image)
    let cardFill = isWindow ? Palette.pureWhite : sampleCornerColor(of: source)

    drawFloatingCardBase(in: ctx, rect: cardRect, radius: cornerRadius, fill: cardFill, alpha: alpha)

    let path = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    ctx.saveGState()
    ctx.setAlpha(alpha)

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let imgW = CGFloat(source.width)
    let imgH = CGFloat(source.height)

    if isWindow {
        // Aspect-fill gently so the macOS window fills the rounded card edge-to-edge cleanly
        let scale = max(cardRect.width / imgW, cardRect.height / imgH) * zoom
        let drawW = imgW * scale
        let drawH = imgH * scale
        let drawRect = CGRect(
            x: cardRect.midX - drawW / 2.0,
            y: cardRect.midY - drawH / 2.0,
            width: drawW,
            height: drawH
        )
        ctx.draw(source, in: drawRect)
    } else {
        // Pet scenes sit centered on their matching #F1F4F8 light studio surface with comfortable breathing room
        let padX: CGFloat = 28
        let padY: CGFloat = 20
        let availW = cardRect.width - padX * 2
        let availH = cardRect.height - padY * 2
        let scale = min(availW / imgW, availH / imgH) * zoom
        let drawW = imgW * scale
        let drawH = imgH * scale
        let drawRect = CGRect(
            x: cardRect.midX - drawW / 2.0,
            y: cardRect.midY - drawH / 2.0,
            width: drawW,
            height: drawH
        )
        ctx.draw(source, in: drawRect)
    }
    ctx.restoreGState()

    // Crisp subtle hairline border
    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.12])!)
    ctx.setLineWidth(1.5)
    ctx.strokePath()

    ctx.restoreGState()
}

func drawOpeningSplashCard(
    icon: CGImage?,
    in ctx: CGContext,
    cardRect: CGRect,
    cornerRadius: CGFloat,
    alpha: CGFloat,
    progress: Double
) {
    drawFloatingCardBase(in: ctx, rect: cardRect, radius: cornerRadius, fill: Palette.pureWhite, alpha: alpha)
    let path = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.setAlpha(alpha)

    // Subtle lift on icon entrance
    let ease = CGFloat(smoothstep(min(1.0, progress * 2.4)))
    let iconScale = 0.90 + 0.10 * ease

    if let icon {
        let baseSz: CGFloat = 152
        let sz = baseSz * iconScale
        let iconRect = CGRect(
            x: cardRect.midX - sz / 2.0,
            y: cardRect.midY - sz / 2.0 + 36,
            width: sz,
            height: sz
        )
        let iconPath = CGPath(roundedRect: iconRect, cornerWidth: sz * 0.23, cornerHeight: sz * 0.23, transform: nil)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -10),
            blur: 28,
            color: CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.16])!
        )
        ctx.addPath(iconPath)
        ctx.setFillColor(Palette.pureWhite)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(iconPath)
        ctx.clip()
        ctx.draw(icon, in: iconRect)
        ctx.restoreGState()
    }

    _ = drawText(
        "Opening ironpet...",
        in: ctx,
        at: CGPoint(x: cardRect.midX, y: cardRect.midY - 94),
        font: makeFont(size: 38, weight: .medium, rounded: true),
        color: Palette.ink,
        alignment: .center,
        kern: -0.6
    )

    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.10])!)
    ctx.setLineWidth(1.5)
    ctx.strokePath()
    ctx.restoreGState()
}

func drawOutroCard(
    icon: CGImage?,
    petsStrip: CGImage?,
    in ctx: CGContext,
    cardRect: CGRect,
    cornerRadius: CGFloat,
    alpha: CGFloat,
    localProgress: Double
) {
    let ease = CGFloat(smoothstep(min(1.0, localProgress * 2.4)))
    let yOff = (1.0 - ease) * 14.0

    drawFloatingCardBase(in: ctx, rect: cardRect, radius: cornerRadius, fill: Palette.pureWhite, alpha: alpha)
    let path = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.setAlpha(alpha)

    if let petsStrip {
        let maxW = cardRect.width * 0.84
        let scale = maxW / CGFloat(petsStrip.width)
        let w = CGFloat(petsStrip.width) * scale
        let h = CGFloat(petsStrip.height) * scale
        let rect = CGRect(x: cardRect.midX - w / 2.0, y: cardRect.minY + cardRect.height * 0.50 - yOff, width: w, height: h)
        ctx.draw(petsStrip, in: rect)
    } else if let icon {
        let sz: CGFloat = 148
        let rect = CGRect(x: cardRect.midX - sz / 2.0, y: cardRect.midY + 40 - yOff, width: sz, height: sz)
        let p = CGPath(roundedRect: rect, cornerWidth: 34, cornerHeight: 34, transform: nil)
        ctx.saveGState()
        ctx.addPath(p)
        ctx.clip()
        ctx.draw(icon, in: rect)
        ctx.restoreGState()
    }

    _ = drawText(
        "Meet your pet.",
        in: ctx,
        at: CGPoint(x: cardRect.midX, y: cardRect.minY + cardRect.height * 0.34 - yOff),
        font: makeFont(size: 64, weight: .bold, rounded: true),
        color: Palette.ink,
        alignment: .center,
        kern: -1.2
    )

    _ = drawText(
        "Open-source · Free · Private on your Mac",
        in: ctx,
        at: CGPoint(x: cardRect.midX, y: cardRect.minY + cardRect.height * 0.25 - yOff),
        font: makeFont(size: 26, weight: .medium, rounded: false),
        color: Palette.muted,
        alignment: .center
    )

    let pillW: CGFloat = 220
    let pillH: CGFloat = 56
    let pillRect = CGRect(
        x: cardRect.midX - pillW / 2.0,
        y: cardRect.minY + cardRect.height * 0.10 - yOff,
        width: pillW,
        height: pillH
    )
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2.0, cornerHeight: pillH / 2.0, transform: nil)
    ctx.addPath(pillPath)
    ctx.setFillColor(Palette.accentBlue)
    ctx.fillPath()

    _ = drawText(
        "ironpet.ai",
        in: ctx,
        at: CGPoint(x: cardRect.midX, y: pillRect.midY - 9),
        font: makeFont(size: 26, weight: .bold, rounded: true),
        color: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        alignment: .center
    )

    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.10])!)
    ctx.setLineWidth(1.5)
    ctx.strokePath()
    ctx.restoreGState()
}

func drawFooterBar(
    icon: CGImage?,
    chapterText: String,
    chapterAlpha: CGFloat,
    layout: StageLayout,
    in ctx: CGContext
) {
    let cs = Palette.cs
    let leftX = layout.stageRect.minX
    let midY = layout.footerMidY

    // Left: App icon + clean tagline (Nod footer bar signature)
    let iconSize: CGFloat = 68
    let iconRect = CGRect(x: leftX, y: midY - iconSize / 2.0, width: iconSize, height: iconSize)
    if let icon {
        let iconPath = CGPath(roundedRect: iconRect, cornerWidth: 16, cornerHeight: 16, transform: nil)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4),
            blur: 14,
            color: CGColor(colorSpace: cs, components: [0.11, 0.125, 0.15, 0.15])!
        )
        ctx.addPath(iconPath)
        ctx.setFillColor(Palette.pureWhite)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(iconPath)
        ctx.clip()
        ctx.draw(icon, in: iconRect)
        ctx.restoreGState()
    }

    _ = drawText(
        "Open-source personal superhero on your Mac",
        in: ctx,
        at: CGPoint(x: leftX + iconSize + 26, y: midY - 14),
        font: makeFont(size: 38, weight: .medium, rounded: true),
        color: Palette.ink,
        alignment: .left,
        kern: -0.7
    )

    // Right: understated chapter indicator pill (never obstructs top-left or app content)
    guard !chapterText.isEmpty && chapterAlpha > 0.01 else { return }
    let font = makeFont(size: 23, weight: .semibold, rounded: true)
    let attr = NSAttributedString(string: chapterText, attributes: [.font: font])
    let textW = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(attr), [.useGlyphPathBounds]).width
    let pillW = textW + 58
    let pillH: CGFloat = 48
    let pillRect = CGRect(x: layout.stageRect.maxX - pillW, y: midY - pillH / 2.0, width: pillW, height: pillH)
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2.0, cornerHeight: pillH / 2.0, transform: nil)

    ctx.saveGState()
    ctx.setAlpha(chapterAlpha)
    ctx.addPath(pillPath)
    ctx.setFillColor(Palette.pureWhite)
    ctx.fillPath()
    ctx.addPath(pillPath)
    ctx.setStrokeColor(Palette.line)
    ctx.setLineWidth(1.5)
    ctx.strokePath()

    ctx.setFillColor(Palette.accentBlue)
    ctx.fillEllipse(in: CGRect(x: pillRect.minX + 18, y: pillRect.midY - 5, width: 10, height: 10))

    _ = drawText(
        chapterText,
        in: ctx,
        at: CGPoint(x: pillRect.minX + 38, y: pillRect.midY - 8),
        font: font,
        color: Palette.muted,
        alignment: .left
    )
    ctx.restoreGState()
}

func frameImage(for scene: PreparedScene, localTime: Double) -> CGImage? {
    guard !scene.clips.isEmpty else { return nil }
    let perClip = scene.totalDuration / Double(scene.clips.count)
    let idx = min(scene.clips.count - 1, max(0, Int(localTime / perClip)))
    let clip = scene.clips[idx]
    let clipLocal = max(0.0, localTime - Double(idx) * perClip)
    let mapped = clip.duration > 0.1 ? min(clip.duration - 0.04, (clipLocal / max(perClip, 0.1)) * clip.duration) : 0.0
    let cm = CMTime(seconds: max(0.0, mapped), preferredTimescale: 600)
    return try? clip.generator.copyCGImage(at: cm, actualTime: nil)
}

func renderScene(
    scene: PreparedScene,
    isFirstScene: Bool,
    localTime: Double,
    alpha: CGFloat,
    in ctx: CGContext,
    layout: StageLayout,
    icon: CGImage?,
    petsStrip: CGImage?
) {
    let progress = max(0.0, min(1.0, localTime / max(scene.totalDuration, 0.01)))

    // Scene 1 opens with a brief Nod-style "Opening ironpet..." splash beat
    if isFirstScene {
        let splashHold = 1.25
        let splashFade = 0.40
        if localTime < splashHold + splashFade {
            let splashAlpha = localTime < splashHold ? 1.0 : CGFloat(1.0 - smoothstep((localTime - splashHold) / splashFade))
            drawOpeningSplashCard(
                icon: icon,
                in: ctx,
                cardRect: layout.cardRect,
                cornerRadius: layout.cardRadius,
                alpha: alpha * splashAlpha,
                progress: localTime / splashHold
            )
        }
        if localTime >= splashHold {
            let clipIn = CGFloat(smoothstep((localTime - splashHold) / splashFade))
            let shifted = max(0.0, localTime - splashHold)
            if let img = frameImage(for: scene, localTime: shifted) {
                let zoom = 1.0 + CGFloat(progress) * 0.015
                drawClipCard(image: img, in: ctx, cardRect: layout.cardRect, cornerRadius: layout.cardRadius, alpha: alpha * clipIn, zoom: zoom)
            }
        }
        return
    }

    if scene.spec.isOutro == true {
        let split = scene.totalDuration * 0.56
        if localTime < split {
            let fadeOut = localTime > (split - 0.45) ? CGFloat(1.0 - smoothstep((localTime - (split - 0.45)) / 0.45)) : 1.0
            if let img = frameImage(for: scene, localTime: localTime) {
                drawClipCard(image: img, in: ctx, cardRect: layout.cardRect, cornerRadius: layout.cardRadius, alpha: alpha * fadeOut, zoom: 1.0 + CGFloat(progress) * 0.015)
            }
        }
        if localTime >= (split - 0.35) {
            let outroLocal = (localTime - (split - 0.35)) / max(scene.totalDuration - (split - 0.35), 0.1)
            let fadeIn = CGFloat(smoothstep(min(1.0, (localTime - (split - 0.35)) / 0.45)))
            drawOutroCard(icon: icon, petsStrip: petsStrip, in: ctx, cardRect: layout.cardRect, cornerRadius: layout.cardRadius, alpha: alpha * fadeIn, localProgress: outroLocal)
        }
        return
    }

    if let img = frameImage(for: scene, localTime: localTime) {
        let zoom = 1.0 + CGFloat(progress) * 0.015
        drawClipCard(image: img, in: ctx, cardRect: layout.cardRect, cornerRadius: layout.cardRadius, alpha: alpha, zoom: zoom)
    }
}

// MARK: - Clean Full-Bleed Light-Mode Poster (Nod style: clean app UI, no corner pills)

func writeJPEG(_ image: CGImage, to url: URL, quality: CGFloat = 0.88) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
        die("failed to create JPEG destination \(url.path)")
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    if !CGImageDestinationFinalize(dest) {
        die("failed to finalize JPEG \(url.path)")
    }
}

func renderCleanPoster(repoRoot: String, width: Int, height: Int, outURL: URL) {
    let ctx = createContext(width: width, height: height)
    let w = CGFloat(width)
    let h = CGFloat(height)

    // Prefer the dedicated crisp 16:9 full-bleed light-mode Chat window (Nod poster style)
    let heroPosterPath = "\(repoRoot)/web/public/videos/hero-poster.jpg"
    if let full = loadCGImage(heroPosterPath) {
        ctx.setFillColor(Palette.pureWhite)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let imgW = CGFloat(full.width)
        let imgH = CGFloat(full.height)
        let scale = max(w / imgW, h / imgH)
        let drawW = imgW * scale
        let drawH = imgH * scale
        ctx.draw(full, in: CGRect(x: (w - drawW) / 2.0, y: (h - drawH) / 2.0, width: drawW, height: drawH))
        guard let cgImage = ctx.makeImage() else { die("failed to create poster image") }
        writeJPEG(cgImage, to: outURL, quality: 0.90)
        return
    }

    // Fallback: clean bright light-mode studio composition
    ctx.setFillColor(Palette.petSurface)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

    // Subtle soft ambient highlight in top-left and bottom-right
    let hl = [
        CGColor(colorSpace: Palette.cs, components: [1.0, 1.0, 1.0, 0.72])!,
        CGColor(colorSpace: Palette.cs, components: [1.0, 1.0, 1.0, 0.0])!,
    ] as CFArray
    if let g = CGGradient(colorsSpace: Palette.cs, colors: hl, locations: [0, 1]) {
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: w * 0.2, y: h * 0.85), startRadius: 0, endCenter: CGPoint(x: w * 0.2, y: h * 0.85), endRadius: w * 0.65, options: [])
    }

    // Crisp light-mode macOS window (Chat or Memory) cleanly composed on the left/center
    let mainPath = "\(repoRoot)/web/public/videos/memory.jpg"
    let petPath = "\(repoRoot)/web/public/videos/pet.jpg"

    if let rawMain = loadCGImage(mainPath) {
        let (mainImg, _) = trimmedWindowClip(rawMain)
        let targetH = h - 72
        let scale = targetH / CGFloat(mainImg.height)
        let cardW = CGFloat(mainImg.width) * scale
        let cardH = targetH
        let cardRect = CGRect(x: 42, y: (h - cardH) / 2.0, width: cardW, height: cardH)
        drawClipCard(image: rawMain, in: ctx, cardRect: cardRect, cornerRadius: 20, alpha: 1.0, zoom: 1.0)
    }

    // Light-mode Ghost + speech bubble cleanly integrated on the right-bottom (zero dark box!)
    if let petImg = loadCGImage(petPath) {
        let pipW: CGFloat = 576
        let pipH = pipW * CGFloat(petImg.height) / CGFloat(petImg.width)
        let pipRect = CGRect(x: w - pipW - 36, y: 42, width: pipW, height: pipH)
        let pipPath = CGPath(roundedRect: pipRect, cornerWidth: 20, cornerHeight: 20, transform: nil)

        drawFloatingCardBase(in: ctx, rect: pipRect, radius: 20, fill: Palette.petSurface, alpha: 1.0)
        ctx.saveGState()
        ctx.addPath(pipPath)
        ctx.clip()
        ctx.draw(petImg, in: pipRect)
        ctx.restoreGState()

        ctx.addPath(pipPath)
        ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.10])!)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
    }

    guard let cgImage = ctx.makeImage() else { die("failed to create poster image") }
    writeJPEG(cgImage, to: outURL, quality: 0.90)
}

func makePixelBuffer(from ctx: CGContext, pool: CVPixelBufferPool, width: Int, height: Int) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let dst = CVPixelBufferGetBaseAddress(buffer), let src = ctx.data else { return nil }
    let dstStride = CVPixelBufferGetBytesPerRow(buffer)
    let srcStride = ctx.bytesPerRow
    let copyBytes = min(dstStride, srcStride)
    for row in 0..<height {
        memcpy(dst.advanced(by: row * dstStride), src.advanced(by: row * srcStride), copyBytes)
    }
    return buffer
}

// MARK: - Main

guard CommandLine.arguments.count == 5 || CommandLine.arguments.count == 6 else {
    die("usage: swift tools/compose_intro_video.swift <manifest.json> <output.mp4> <poster.jpg> <captions.vtt> [stage-backdrop.jpg]")
}

let manifestURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
let posterURL = URL(fileURLWithPath: CommandLine.arguments[3])
let vttURL = URL(fileURLWithPath: CommandLine.arguments[4])
let backdropURL: URL? = CommandLine.arguments.count == 6 ? URL(fileURLWithPath: CommandLine.arguments[5]) : nil

let manifestData = try Data(contentsOf: manifestURL)
let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)

let width = manifest.width
let height = manifest.height
let fps = manifest.fps
let layout = StageLayout(width: CGFloat(width), height: CGFloat(height))

let iconImage = loadCGImage("\(manifest.repoRoot)/Resources/icon-1024.png")
let petsStripImage = loadCGImage("\(manifest.repoRoot)/docs/screenshots/pets.png")

// 0. Pre-render the tactile editorial collage backdrop once
let stageW = Int(layout.stageRect.width.rounded())
let stageH = Int(layout.stageRect.height.rounded())
let collageForVideo = renderCollageBackdrop(width: stageW, height: stageH)

if let backdropURL {
    let fullBackdrop = renderCollageBackdrop(width: width, height: height)
    writeJPEG(fullBackdrop, to: backdropURL, quality: 0.88)
    print("Wrote stage backdrop: \(backdropURL.path)")
}

// 1. Prepare scenes and exact timeline from actual TTS audio durations
var scenes: [PreparedScene] = []
var cursor: Double = 0.0
let crossfade: Double = 0.45

for spec in manifest.scenes {
    let audioURL = URL(fileURLWithPath: spec.audioPath)
    let audioAsset = AVURLAsset(url: audioURL)
    let audioDur = CMTimeGetSeconds(audioAsset.duration)
    guard audioDur.isFinite && audioDur > 0.1 else {
        die("invalid audio duration for \(spec.audioPath)")
    }
    let totalDur = spec.leadIn + audioDur + spec.tailOut
    var loadedClips: [LoadedClip] = []
    for clipPath in spec.clips {
        let asset = AVURLAsset(url: URL(fileURLWithPath: clipPath))
        let dur = CMTimeGetSeconds(asset.duration)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.12, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.12, preferredTimescale: 600)
        loadedClips.append(LoadedClip(asset: asset, duration: dur, generator: gen))
    }
    scenes.append(PreparedScene(
        spec: spec,
        audioAsset: audioAsset,
        audioDuration: audioDur,
        startTime: cursor,
        totalDuration: totalDur,
        clips: loadedClips
    ))
    cursor += totalDur
}

let totalDuration = cursor
let totalFrames = Int((totalDuration * Double(fps)).rounded())
print(String(format: "Composing %d scenes (%.2fs, %d frames @ %dfps)...", scenes.count, totalDuration, totalFrames, fps))

// 2. Write WebVTT captions with exact timestamps
var vttLines = ["WEBVTT", ""]
for scene in scenes {
    let cueStart = scene.startTime + scene.spec.leadIn
    let cueEnd = cueStart + scene.audioDuration
    vttLines.append("\(formatVTTTime(cueStart)) --> \(formatVTTTime(cueEnd))")
    vttLines.append(scene.spec.caption)
    vttLines.append("")
}
try vttLines.joined(separator: "\n").write(to: vttURL, atomically: true, encoding: .utf8)

// 3. Render clean full-bleed light-mode poster JPEG
renderCleanPoster(repoRoot: manifest.repoRoot, width: width, height: height, outURL: posterURL)
print("Wrote poster: \(posterURL.path)")

// 4. Render silent H.264 video to a temporary file
let tempVideoURL = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-intro-video-\(UUID().uuidString).mp4")
try? FileManager.default.removeItem(at: tempVideoURL)

let writer = try AVAssetWriter(outputURL: tempVideoURL, fileType: .mp4)
let videoSettings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 2_200_000,
        AVVideoMaxKeyFrameIntervalKey: fps * 2,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
    ],
]
let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
videoInput.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: videoInput,
    sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
)
writer.add(videoInput)
guard writer.startWriting() else { die("AVAssetWriter startWriting failed: \(writer.error?.localizedDescription ?? "")") }
writer.startSession(atSourceTime: .zero)

let ctx = createContext(width: width, height: height)
guard let pool = adaptor.pixelBufferPool else { die("missing pixelBufferPool") }
let stageClipPath = CGPath(roundedRect: layout.stageRect, cornerWidth: layout.stageRadius, cornerHeight: layout.stageRadius, transform: nil)

for frameIdx in 0..<totalFrames {
    let t = Double(frameIdx) / Double(fps)
    while !videoInput.isReadyForMoreMediaData {
        Thread.sleep(forTimeInterval: 0.002)
    }

    autoreleasepool {
        let w = CGFloat(width)
        let h = CGFloat(height)

        // 1. Clean warm snow-paper outer canvas matching website background (#FAF9F7)
        ctx.setFillColor(Palette.pageSurface)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // 2. Top rounded editorial collage mat
        ctx.saveGState()
        ctx.addPath(stageClipPath)
        ctx.clip()
        ctx.draw(collageForVideo, in: layout.stageRect)

        // Find active scene (and optional outgoing scene for smooth crossfade)
        var currentIdx = scenes.count - 1
        for i in 0..<scenes.count {
            if t >= scenes[i].startTime && t < scenes[i].startTime + scenes[i].totalDuration {
                currentIdx = i
                break
            }
        }
        let cur = scenes[currentIdx]
        let localT = t - cur.startTime

        var footerBadge = cur.spec.badge
        var footerBadgeAlpha: CGFloat = 1.0

        if currentIdx > 0 && localT < crossfade {
            let prev = scenes[currentIdx - 1]
            let p = smoothstep(localT / crossfade)
            renderScene(
                scene: prev,
                isFirstScene: currentIdx - 1 == 0,
                localTime: prev.totalDuration - 0.02,
                alpha: CGFloat(1.0 - p),
                in: ctx,
                layout: layout,
                icon: iconImage,
                petsStrip: petsStripImage
            )
            renderScene(
                scene: cur,
                isFirstScene: false,
                localTime: localT,
                alpha: CGFloat(p),
                in: ctx,
                layout: layout,
                icon: iconImage,
                petsStrip: petsStripImage
            )
            if p < 0.5 {
                footerBadge = prev.spec.badge
                footerBadgeAlpha = CGFloat(1.0 - p * 2.0)
            } else {
                footerBadge = cur.spec.badge
                footerBadgeAlpha = CGFloat((p - 0.5) * 2.0)
            }
        } else {
            let fadeIn = currentIdx == 0 && localT < 0.30 ? CGFloat(smoothstep(localT / 0.30)) : 1.0
            renderScene(
                scene: cur,
                isFirstScene: currentIdx == 0,
                localTime: localT,
                alpha: fadeIn,
                in: ctx,
                layout: layout,
                icon: iconImage,
                petsStrip: petsStripImage
            )
            if cur.spec.isOutro == true {
                let split = cur.totalDuration * 0.56
                if localT > split - 0.45 {
                    footerBadgeAlpha = CGFloat(max(0.0, 1.0 - smoothstep((localT - (split - 0.45)) / 0.45)))
                }
            } else {
                footerBadgeAlpha = fadeIn
            }
        }
        ctx.restoreGState()

        // Subtle crisp hairline around the rounded collage mat
        ctx.addPath(stageClipPath)
        ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.10])!)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        // 3. Clean Nod-style bottom branding bar on snow-paper canvas
        drawFooterBar(
            icon: iconImage,
            chapterText: footerBadge,
            chapterAlpha: footerBadgeAlpha,
            layout: layout,
            in: ctx
        )

        if let pb = makePixelBuffer(from: ctx, pool: pool, width: width, height: height) {
            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: CMTimeScale(fps))
            adaptor.append(pb, withPresentationTime: pts)
        }
    }

    if frameIdx % (fps * 5) == 0 {
        print(String(format: "  rendered %d/%d frames (%.0f%%)", frameIdx, totalFrames, Double(frameIdx) / Double(totalFrames) * 100.0))
    }
}

videoInput.markAsFinished()
let writeSem = DispatchSemaphore(value: 0)
writer.finishWriting { writeSem.signal() }
writeSem.wait()
if writer.status != .completed {
    die("AVAssetWriter failed: \(writer.error?.localizedDescription ?? "unknown")")
}

// 5. Mux video + per-scene voiceover audio tracks into final fast-start MP4
let composition = AVMutableComposition()
let videoAsset = AVURLAsset(url: tempVideoURL)
guard let srcVideoTrack = videoAsset.tracks(withMediaType: .video).first,
      let compVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
    die("failed to create composition video track")
}
try compVideoTrack.insertTimeRange(
    CMTimeRange(start: .zero, duration: videoAsset.duration),
    of: srcVideoTrack,
    at: .zero
)

guard let compAudioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
    die("failed to create composition audio track")
}
for scene in scenes {
    guard let srcAudio = scene.audioAsset.tracks(withMediaType: .audio).first else {
        die("missing audio track in \(scene.spec.audioPath)")
    }
    let insertAt = CMTime(seconds: scene.startTime + scene.spec.leadIn, preferredTimescale: 600)
    try compAudioTrack.insertTimeRange(
        CMTimeRange(start: .zero, duration: scene.audioAsset.duration),
        of: srcAudio,
        at: insertAt
    )
}

try? FileManager.default.removeItem(at: outputURL)
guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
    die("failed to create AVAssetExportSession")
}
exporter.outputURL = outputURL
exporter.outputFileType = .mp4
exporter.shouldOptimizeForNetworkUse = true

let exportSem = DispatchSemaphore(value: 0)
exporter.exportAsynchronously { exportSem.signal() }
exportSem.wait()

try? FileManager.default.removeItem(at: tempVideoURL)

if exporter.status != .completed {
    die("export failed: \(exporter.error?.localizedDescription ?? "unknown")")
}

print("Wrote intro video: \(outputURL.path)")
