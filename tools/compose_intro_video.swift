import AppKit
import AVFoundation
import CoreGraphics
import CoreText
import Foundation

// Composes web/public/videos/intro.mp4, intro.jpg, intro.vtt, and optional stage-backdrop.jpg
// in a clean, full-screen macOS light-studio style so the real app UI fills the frame sharply.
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
    static let pureWhite = CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!
    static let petSurface = CGColor(colorSpace: cs, components: [0.945, 0.955, 0.973, 1.0])!
    static let ink = NSColor(srgbRed: 0.110, green: 0.125, blue: 0.149, alpha: 1.0)
    static let muted = NSColor(srgbRed: 0.353, green: 0.380, blue: 0.427, alpha: 1.0)
    static let accentBlue = CGColor(colorSpace: cs, components: [0.145, 0.388, 0.922, 1.0])!
    static let line = CGColor(colorSpace: cs, components: [0.110, 0.125, 0.149, 0.10])!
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

// MARK: - Clean macOS Light-Studio Wallpaper Backdrop

func renderStudioBackdrop(width: Int, height: Int) -> CGImage {
    let ctx = createContext(width: width, height: height)
    let w = CGFloat(width)
    let h = CGFloat(height)
    let cs = Palette.cs

    // Soft daylight macOS wallpaper gradient (warm snow to pale sky blue, zero noisy grain)
    let baseColors = [
        CGColor(colorSpace: cs, components: [0.914, 0.937, 0.969, 1.0])!, // bottom-right cool ice
        CGColor(colorSpace: cs, components: [0.953, 0.957, 0.969, 1.0])!, // middle clean cloud
        CGColor(colorSpace: cs, components: [0.973, 0.965, 0.953, 1.0])!, // top-left warm snow
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: baseColors, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: w, y: 0),
            end: CGPoint(x: 0, y: h),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Subtle ambient blue-ice bloom on the upper right
    let iceColors = [
        CGColor(colorSpace: cs, components: [0.78, 0.87, 0.99, 0.48])!,
        CGColor(colorSpace: cs, components: [0.78, 0.87, 0.99, 0.0])!,
    ] as CFArray
    if let g = CGGradient(colorsSpace: cs, colors: iceColors, locations: [0, 1]) {
        ctx.drawRadialGradient(
            g,
            startCenter: CGPoint(x: w * 0.86, y: h * 0.82),
            startRadius: 0,
            endCenter: CGPoint(x: w * 0.86, y: h * 0.82),
            endRadius: w * 0.55,
            options: []
        )
    }

    // Subtle soft blush-warm bloom on the lower left
    let warmColors = [
        CGColor(colorSpace: cs, components: [0.99, 0.91, 0.89, 0.42])!,
        CGColor(colorSpace: cs, components: [0.99, 0.91, 0.89, 0.0])!,
    ] as CFArray
    if let g = CGGradient(colorsSpace: cs, colors: warmColors, locations: [0, 1]) {
        ctx.drawRadialGradient(
            g,
            startCenter: CGPoint(x: w * 0.14, y: h * 0.18),
            startRadius: 0,
            endCenter: CGPoint(x: w * 0.14, y: h * 0.18),
            endRadius: w * 0.48,
            options: []
        )
    }

    guard let img = ctx.makeImage() else { die("failed to bake studio backdrop") }
    return img
}

// MARK: - Full-Frame Layout (UI fills ~85% of the 1920x1080 screen)

struct StageLayout {
    let width: CGFloat
    let height: CGFloat
    let menuBarHeight: CGFloat = 46
    /// Generous window frame filling nearly the entire desktop below the menu bar
    let windowArea: CGRect
    let cardRadius: CGFloat = 20

    init(width: CGFloat, height: CGFloat) {
        self.width = width
        self.height = height
        let padX: CGFloat = 72
        let padTop: CGFloat = 24
        let padBottom: CGFloat = 28
        self.windowArea = CGRect(
            x: padX,
            y: padBottom,
            width: width - padX * 2,
            height: height - menuBarHeight - padTop - padBottom
        )
    }
}

func drawMenuBar(
    icon: CGImage?,
    chapterText: String,
    chapterAlpha: CGFloat,
    layout: StageLayout,
    in ctx: CGContext
) {
    let cs = Palette.cs
    let barRect = CGRect(x: 0, y: layout.height - layout.menuBarHeight, width: layout.width, height: layout.menuBarHeight)

    // Translucent light macOS menu bar
    ctx.saveGState()
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.72])!)
    ctx.fill(barRect)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [0.11, 0.125, 0.15, 0.08])!)
    ctx.fill(CGRect(x: 0, y: barRect.minY, width: layout.width, height: 1))

    let midY = barRect.midY
    var x: CGFloat = 24

    // Subtle app icon in menu bar
    if let icon {
        let iconSz: CGFloat = 22
        let iconRect = CGRect(x: x, y: midY - iconSz / 2.0, width: iconSz, height: iconSz)
        let p = CGPath(roundedRect: iconRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.saveGState()
        ctx.addPath(p)
        ctx.clip()
        ctx.draw(icon, in: iconRect)
        ctx.restoreGState()
        x += iconSz + 12
    }

    let appFont = makeFont(size: 18, weight: .bold, rounded: false)
    let menuFont = makeFont(size: 17, weight: .regular, rounded: false)
    let appSize = drawText("ironpet", in: ctx, at: CGPoint(x: x, y: midY - 6), font: appFont, color: Palette.ink)
    x += appSize.width + 24

    for item in ["File", "Edit", "View", "Window", "Help"] {
        let sz = drawText(item, in: ctx, at: CGPoint(x: x, y: midY - 6), font: menuFont, color: Palette.muted)
        x += sz.width + 22
    }

    // Right side: clock + understated chapter pill
    let clockFont = makeFont(size: 17, weight: .medium, rounded: false)
    let clockStr = "Tue 9:41"
    let clockSz = drawText(
        clockStr,
        in: ctx,
        at: CGPoint(x: layout.width - 24, y: midY - 6),
        font: clockFont,
        color: Palette.ink,
        alignment: .right
    )

    if !chapterText.isEmpty && chapterAlpha > 0.01 {
        let pillFont = makeFont(size: 16, weight: .semibold, rounded: true)
        let attr = NSAttributedString(string: chapterText, attributes: [.font: pillFont])
        let textW = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(attr), [.useGlyphPathBounds]).width
        let pillW = textW + 40
        let pillH: CGFloat = 30
        let pillRect = CGRect(
            x: layout.width - 24 - clockSz.width - 20 - pillW,
            y: midY - pillH / 2.0,
            width: pillW,
            height: pillH
        )
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2.0, cornerHeight: pillH / 2.0, transform: nil)

        ctx.saveGState()
        ctx.setAlpha(chapterAlpha)
        ctx.addPath(pillPath)
        ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.92])!)
        ctx.fillPath()
        ctx.addPath(pillPath)
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.11, 0.125, 0.15, 0.12])!)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        ctx.setFillColor(Palette.accentBlue)
        ctx.fillEllipse(in: CGRect(x: pillRect.minX + 12, y: pillRect.midY - 4, width: 8, height: 8))

        _ = drawText(
            chapterText,
            in: ctx,
            at: CGPoint(x: pillRect.minX + 26, y: pillRect.midY - 5.5),
            font: pillFont,
            color: Palette.ink
        )
        ctx.restoreGState()
    }

    ctx.restoreGState()
}

func trimmedWindowClip(_ image: CGImage) -> (image: CGImage, isWindow: Bool) {
    // PreviewVideos pads 1560x1120 macOS windows by 96px on each side -> 1752x1312.
    // Crop the exact 96px margin so only the crisp macOS window remains.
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

    // Soft ambient macOS window shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 44,
        color: CGColor(colorSpace: Palette.cs, components: [0.07, 0.10, 0.16, 0.18])!
    )
    ctx.addPath(path)
    ctx.setFillColor(fill)
    ctx.fillPath()
    ctx.restoreGState()

    // Crisp contact shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -3),
        blur: 10,
        color: CGColor(colorSpace: Palette.cs, components: [0.07, 0.10, 0.16, 0.10])!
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
    area: CGRect,
    cornerRadius: CGFloat,
    alpha: CGFloat,
    zoom: CGFloat = 1.0
) {
    let (source, isWindow) = trimmedWindowClip(image)
    let imgW = CGFloat(source.width)
    let imgH = CGFloat(source.height)

    // Size the card generously to fit the full window area with zero awkward cropping.
    let cardRect: CGRect
    if isWindow {
        // 1560x1120 window aspect ratio (~1.393) fills full height (~982px -> ~1368x982), huge and crisp!
        let fitScale = min(area.width / imgW, area.height / imgH)
        let cardW = (imgW * fitScale).rounded()
        let cardH = (imgH * fitScale).rounded()
        cardRect = CGRect(
            x: area.midX - cardW / 2.0,
            y: area.midY - cardH / 2.0,
            width: cardW,
            height: cardH
        )
    } else {
        // Pet bubble scenes (pet.mp4, welcome.mp4, multi.mp4): wide studio canvas filling ~80% of screen
        let cardW = min(area.width, 1380)
        let cardH = min(area.height, 960)
        cardRect = CGRect(
            x: area.midX - cardW / 2.0,
            y: area.midY - cardH / 2.0,
            width: cardW,
            height: cardH
        )
    }

    let cardFill = isWindow ? Palette.pureWhite : sampleCornerColor(of: source)
    drawFloatingCardBase(in: ctx, rect: cardRect, radius: cornerRadius, fill: cardFill, alpha: alpha)

    let path = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    ctx.saveGState()
    ctx.setAlpha(alpha)

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    if isWindow {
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
        let padX: CGFloat = 24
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

    // Crisp hairline border
    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.12])!)
    ctx.setLineWidth(1.5)
    ctx.strokePath()

    ctx.restoreGState()
}

func drawOutroCard(
    icon: CGImage?,
    petsStrip: CGImage?,
    in ctx: CGContext,
    area: CGRect,
    cornerRadius: CGFloat,
    alpha: CGFloat,
    localProgress: Double
) {
    let cardW = min(area.width, 1380)
    let cardH = min(area.height, 960)
    let cardRect = CGRect(
        x: area.midX - cardW / 2.0,
        y: area.midY - cardH / 2.0,
        width: cardW,
        height: cardH
    )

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
        let sz: CGFloat = 156
        let rect = CGRect(x: cardRect.midX - sz / 2.0, y: cardRect.midY + 48 - yOff, width: sz, height: sz)
        let p = CGPath(roundedRect: rect, cornerWidth: 36, cornerHeight: 36, transform: nil)
        ctx.saveGState()
        ctx.addPath(p)
        ctx.clip()
        ctx.draw(icon, in: rect)
        ctx.restoreGState()
    }

    _ = drawText(
        "Your personal AI superhero.",
        in: ctx,
        at: CGPoint(x: cardRect.midX, y: cardRect.minY + cardRect.height * 0.34 - yOff),
        font: makeFont(size: 66, weight: .bold, rounded: true),
        color: Palette.ink,
        alignment: .center,
        kern: -1.4
    )

    _ = drawText(
        "Free · MIT open source · Local on your Mac",
        in: ctx,
        at: CGPoint(x: cardRect.midX, y: cardRect.minY + cardRect.height * 0.25 - yOff),
        font: makeFont(size: 28, weight: .medium, rounded: false),
        color: Palette.muted,
        alignment: .center
    )

    let pillW: CGFloat = 240
    let pillH: CGFloat = 60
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
        at: CGPoint(x: cardRect.midX, y: pillRect.midY - 10),
        font: makeFont(size: 28, weight: .bold, rounded: true),
        color: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        alignment: .center
    )

    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.10])!)
    ctx.setLineWidth(1.5)
    ctx.strokePath()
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
    localTime: Double,
    alpha: CGFloat,
    in ctx: CGContext,
    layout: StageLayout,
    icon: CGImage?,
    petsStrip: CGImage?
) {
    let progress = max(0.0, min(1.0, localTime / max(scene.totalDuration, 0.01)))

    if scene.spec.isOutro == true {
        let split = scene.totalDuration * 0.68
        if localTime < split {
            let fadeOut = localTime > (split - 0.42) ? CGFloat(1.0 - smoothstep((localTime - (split - 0.42)) / 0.42)) : 1.0
            if let img = frameImage(for: scene, localTime: localTime) {
                drawClipCard(
                    image: img,
                    in: ctx,
                    area: layout.windowArea,
                    cornerRadius: layout.cardRadius,
                    alpha: alpha * fadeOut,
                    zoom: 1.0 + CGFloat(progress) * 0.012
                )
            }
        }
        if localTime >= (split - 0.32) {
            let outroLocal = (localTime - (split - 0.32)) / max(scene.totalDuration - (split - 0.32), 0.1)
            let fadeIn = CGFloat(smoothstep(min(1.0, (localTime - (split - 0.32)) / 0.42)))
            drawOutroCard(
                icon: icon,
                petsStrip: petsStrip,
                in: ctx,
                area: layout.windowArea,
                cornerRadius: layout.cardRadius,
                alpha: alpha * fadeIn,
                localProgress: outroLocal
            )
        }
        return
    }

    if let img = frameImage(for: scene, localTime: localTime) {
        let zoom = 1.0 + CGFloat(progress) * 0.012
        drawClipCard(
            image: img,
            in: ctx,
            area: layout.windowArea,
            cornerRadius: layout.cardRadius,
            alpha: alpha,
            zoom: zoom
        )
    }
}

// MARK: - Poster JPEG

func writeJPEG(_ image: CGImage, to url: URL, quality: CGFloat = 0.92) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
        die("failed to create JPEG destination \(url.path)")
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    if !CGImageDestinationFinalize(dest) {
        die("failed to finalize JPEG \(url.path)")
    }
}

func renderCleanPoster(repoRoot: String, backdrop: CGImage, icon: CGImage?, layout: StageLayout, outURL: URL) {
    let width = Int(layout.width)
    let height = Int(layout.height)
    let ctx = createContext(width: width, height: height)

    ctx.draw(backdrop, in: CGRect(x: 0, y: 0, width: layout.width, height: layout.height))

    let heroPosterPath = "\(repoRoot)/web/public/videos/hero-poster.jpg"
    let fallbackPath = "\(repoRoot)/web/public/videos/memory.jpg"
    if let full = loadCGImage(heroPosterPath) {
        // Place the crisp 16:9 chat window generously inside the desktop area
        let padX: CGFloat = 64
        let padY: CGFloat = 24
        let availW = layout.width - padX * 2
        let availH = layout.height - layout.menuBarHeight - padY * 2
        let imgW = CGFloat(full.width)
        let imgH = CGFloat(full.height)
        let scale = min(availW / imgW, availH / imgH)
        let cardW = (imgW * scale).rounded()
        let cardH = (imgH * scale).rounded()
        let cardRect = CGRect(
            x: (layout.width - cardW) / 2.0,
            y: padY + (availH - cardH) / 2.0,
            width: cardW,
            height: cardH
        )
        drawFloatingCardBase(in: ctx, rect: cardRect, radius: layout.cardRadius, fill: Palette.pureWhite, alpha: 1.0)
        let p = CGPath(roundedRect: cardRect, cornerWidth: layout.cardRadius, cornerHeight: layout.cardRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(p)
        ctx.clip()
        ctx.draw(full, in: cardRect)
        ctx.restoreGState()
        ctx.addPath(p)
        ctx.setStrokeColor(CGColor(colorSpace: Palette.cs, components: [0.11, 0.125, 0.15, 0.12])!)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
    } else if let raw = loadCGImage(fallbackPath) {
        drawClipCard(image: raw, in: ctx, area: layout.windowArea, cornerRadius: layout.cardRadius, alpha: 1.0, zoom: 1.0)
    }

    drawMenuBar(icon: icon, chapterText: "Local on Mac", chapterAlpha: 1.0, layout: layout, in: ctx)

    guard let cgImage = ctx.makeImage() else { die("failed to create poster image") }
    writeJPEG(cgImage, to: outURL, quality: 0.92)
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

// 0. Pre-render clean daylight macOS studio wallpaper once
let backdrop = renderStudioBackdrop(width: width, height: height)

if let backdropURL {
    writeJPEG(backdrop, to: backdropURL, quality: 0.90)
    print("Wrote stage backdrop: \(backdropURL.path)")
}

// 1. Prepare scenes and exact timeline from actual TTS audio durations
var scenes: [PreparedScene] = []
var cursor: Double = 0.0
let crossfade: Double = 0.40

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
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.015, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.015, preferredTimescale: 600)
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

// 3. Render crisp poster JPEG
renderCleanPoster(repoRoot: manifest.repoRoot, backdrop: backdrop, icon: iconImage, layout: layout, outURL: posterURL)
print("Wrote poster: \(posterURL.path)")

// 4. Render high-quality H.264 video (6.5 Mbps High profile for razor-sharp macOS UI text)
let tempVideoURL = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-intro-video-\(UUID().uuidString).mp4")
try? FileManager.default.removeItem(at: tempVideoURL)

let writer = try AVAssetWriter(outputURL: tempVideoURL, fileType: .mp4)
let videoSettings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 6_500_000,
        AVVideoMaxKeyFrameIntervalKey: fps * 2,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoAllowFrameReorderingKey: true,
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

for frameIdx in 0..<totalFrames {
    let t = Double(frameIdx) / Double(fps)
    while !videoInput.isReadyForMoreMediaData {
        Thread.sleep(forTimeInterval: 0.002)
    }

    autoreleasepool {
        let w = CGFloat(width)
        let h = CGFloat(height)

        // 1. Clean full-frame macOS daylight studio wallpaper
        ctx.draw(backdrop, in: CGRect(x: 0, y: 0, width: w, height: h))

        // 2. Active scene (and outgoing scene during smooth crossfade)
        var currentIdx = scenes.count - 1
        for i in 0..<scenes.count {
            if t >= scenes[i].startTime && t < scenes[i].startTime + scenes[i].totalDuration {
                currentIdx = i
                break
            }
        }
        let cur = scenes[currentIdx]
        let localT = t - cur.startTime

        var chapterText = cur.spec.badge
        var chapterAlpha: CGFloat = 1.0

        if currentIdx > 0 && localT < crossfade {
            let prev = scenes[currentIdx - 1]
            let p = smoothstep(localT / crossfade)
            renderScene(
                scene: prev,
                localTime: prev.totalDuration - 0.02,
                alpha: CGFloat(1.0 - p),
                in: ctx,
                layout: layout,
                icon: iconImage,
                petsStrip: petsStripImage
            )
            renderScene(
                scene: cur,
                localTime: localT,
                alpha: CGFloat(p),
                in: ctx,
                layout: layout,
                icon: iconImage,
                petsStrip: petsStripImage
            )
            if p < 0.5 {
                chapterText = prev.spec.badge
                chapterAlpha = CGFloat(1.0 - p * 2.0)
            } else {
                chapterText = cur.spec.badge
                chapterAlpha = CGFloat((p - 0.5) * 2.0)
            }
        } else {
            let fadeIn = currentIdx == 0 && localT < 0.25 ? CGFloat(smoothstep(localT / 0.25)) : 1.0
            renderScene(
                scene: cur,
                localTime: localT,
                alpha: fadeIn,
                in: ctx,
                layout: layout,
                icon: iconImage,
                petsStrip: petsStripImage
            )
            if cur.spec.isOutro == true {
                let split = cur.totalDuration * 0.68
                if localT > split - 0.42 {
                    chapterAlpha = CGFloat(max(0.0, 1.0 - smoothstep((localT - (split - 0.42)) / 0.42)))
                }
            } else {
                chapterAlpha = fadeIn
            }
        }

        // 3. Crisp macOS menu bar at top with understated chapter pill (leaves bottom 100% clear)
        drawMenuBar(
            icon: iconImage,
            chapterText: chapterText,
            chapterAlpha: chapterAlpha,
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
