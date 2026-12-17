import AppKit
import IronPetKit
import SwiftUI
import XCTest
import IronPetCore
@testable import IronPet

/// Renders every state of the Lantern look, light and dark, offscreen with ImageRenderer (no window is opened). Runs only when
/// IRONPET_V4_PICTURES names a folder.
@MainActor
final class DesktopLanternPicturesTests: XCTestCase {
    private func png(_ image: CGImage, to path: String) throws {
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// A made-up calendar window to draw the highlights on.
    private struct MockWindow: View {
        var dark: Bool
        var body: some View {
            let ink = dark ? Color.white : Color.black
            ZStack(alignment: .topLeading) {
                Rectangle().fill(dark ? Color(white: 0.17) : Color(white: 0.97))
                Rectangle().fill(dark ? Color(white: 0.22) : Color(white: 0.92)).frame(height: 44)
                Text("March 2027").font(.system(size: 16, weight: .bold)).foregroundStyle(ink).offset(x: 16, y: 12)
                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor).frame(width: 90, height: 26).overlay(Text("New event").font(.system(size: 12)).foregroundStyle(.white)).offset(x: 500, y: 9)
                ForEach(0..<5) { row in
                    Rectangle().fill(ink.opacity(0.07)).frame(width: 600, height: 1).offset(x: 20, y: CGFloat(110 + row * 50))
                }
                RoundedRectangle(cornerRadius: 5).fill(Color.green.opacity(0.35)).frame(width: 120, height: 36).overlay(Text("Team catch-up").font(.system(size: 11)).foregroundStyle(ink)).offset(x: 40, y: 120)
                RoundedRectangle(cornerRadius: 6).strokeBorder(ink.opacity(0.25)).frame(width: 300, height: 28).overlay(Text("Harbour walk").font(.system(size: 12)).foregroundStyle(ink)).offset(x: 40, y: 330)
            }
            .frame(width: 640, height: 400)
        }
    }

    private func highlightPicture(_ name: String, dark: Bool, folder: String, draw: (DesktopOverlayCanvas, CGFloat) -> Void) throws {
        let size = CGSize(width: 640, height: 400)
        let renderer = ImageRenderer(content: MockWindow(dark: dark))
        renderer.scale = 2
        guard let background = renderer.cgImage else { return XCTFail("no background") }
        let canvas = DesktopOverlayCanvas(frame: CGRect(origin: .zero, size: size))
        canvas.still = true
        draw(canvas, size.height)
        guard let context = CGContext(data: nil, width: 1280, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return XCTFail("no context") }
        context.draw(background, in: CGRect(x: 0, y: 0, width: 1280, height: 800))
        context.scaleBy(x: 2, y: 2)
        canvas.layer?.render(in: context)
        guard let image = context.makeImage() else { return XCTFail("no image") }
        try png(image, to: "\(folder)/\(name)-\(dark ? "dark" : "light").png")
    }

    func testRenderHighlightPictures() throws {
        guard let folder = ProcessInfo.processInfo.environment["IRONPET_V4_PICTURES"] else { throw XCTSkip("set IRONPET_V4_PICTURES to render") }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for dark in [false, true] {
            // Coordinates below are from the top-left; the canvas is from the bottom-left.
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ height: CGFloat) -> CGRect { CGRect(x: x, y: height - y - h, width: w, height: h) }
            try highlightPicture("20-outline-and-label", dark: dark, folder: folder) { canvas, height in
                canvas.show(.outline(rect(500, 9, 90, 26, height)), label: "Pressing \u{201C}New event\u{201D}", drop: nil, effect: .none, calm: false)
                canvas.flyFlame(to: CGPoint(x: 590, y: height - 22), duration: 0, fade: false)
            }
            try highlightPicture("21-click-ripple-sparks", dark: dark, folder: folder) { canvas, height in
                canvas.show(.outline(rect(500, 9, 90, 26, height)), label: "Pressing \u{201C}New event\u{201D}", drop: nil, effect: .click, calm: false)
                canvas.flyFlame(to: CGPoint(x: 545, y: height - 22), duration: 0, fade: false)
            }
            try highlightPicture("22-ember-trail", dark: dark, folder: folder) { canvas, height in
                canvas.flyFlame(to: CGPoint(x: 120, y: height - 300), duration: 0, fade: false)
                canvas.show(.outline(rect(40, 330, 300, 28, height)), label: "Typing into \u{201C}Title\u{201D}", drop: nil, effect: .typing, calm: false)
                canvas.flyFlame(to: CGPoint(x: 54, y: height - 344), duration: 0.2, fade: false)
            }
            try highlightPicture("23-drag-outlines", dark: dark, folder: folder) { canvas, height in
                canvas.show(.outline(rect(40, 120, 120, 36, height)), label: "Dragging \u{201C}Team catch-up\u{201D}", drop: .outline(rect(300, 220, 140, 40, height)),
                            effect: .drag, calm: false)
                canvas.flyFlame(to: CGPoint(x: 100, y: height - 138), duration: 0, fade: false)
            }
            try highlightPicture("24-ring-at-a-point", dark: dark, folder: folder) { canvas, height in
                canvas.show(.ring(CGPoint(x: 400, y: height - 250)), label: "Clicking on the screen", drop: nil, effect: .click, calm: false)
                canvas.flyFlame(to: CGPoint(x: 400, y: height - 250), duration: 0, fade: false)
            }
        }
        // The bunny next to the lantern and the capsule.
        guard let path = ProcessInfo.processInfo.environment["IRONPET_BUNNY"], let atlas = Atlas.load(URL(fileURLWithPath: path)),
              let frame = atlas.frame(.idle, 0) else { return }
        for scheme in [ColorScheme.light, .dark] {
            let model = DesktopAgentPillModel()
            model.mode = .working
            model.presence = .typing
            model.title = "Typing into \u{201C}Title\u{201D}"
            model.detail = "Put the harbour walk on Saturday at ten, and tell Nora"
            model.micOpen = true
            model.level = 0.5
            let view = HStack(alignment: .bottom, spacing: 0) {
                Image(decorative: frame, scale: 2).resizable().frame(width: 96, height: 104)
                DesktopLanternView(model: model).offset(x: -18, y: -6)
                DesktopAgentPillView(model: model).padding(.leading, 8)
            }
            .padding(20)
            .background(scheme == .dark ? Color(white: 0.2) : Color(red: 0.84, green: 0.89, blue: 0.87))
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.cgImage else { return XCTFail("no bunny image") }
            try png(image, to: "\(folder)/30-bunny-with-lantern-\(scheme == .dark ? "dark" : "light").png")
        }
    }

    func testRenderStatePictures() throws {
        guard let folder = ProcessInfo.processInfo.environment["IRONPET_V4_PICTURES"] else { throw XCTSkip("set IRONPET_V4_PICTURES to render") }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        struct Case { var name: String; var mode: DesktopAgentPillModel.Mode; var presence: DesktopPresence; var title: String; var detail: String
            var mic = false; var level = 0.0; var heard = ""; var fix: DesktopCapsule.Correction?; var countdown: Double?; var step: String?; var resumable = false }
        let request = "Put the harbour walk on Saturday at ten, and tell Nora"
        let cases = [
            Case(name: "01-activated", mode: .working, presence: .activated, title: "Starting the microphone\u{2026}", detail: ""),
            Case(name: "02-listening", mode: .listening, presence: .listening, title: "Listening", detail: request, mic: true, level: 0.7),
            Case(name: "03-got-it", mode: .working, presence: .gotIt, title: "Got it", detail: request, mic: true),
            Case(name: "04-on-the-way", mode: .working, presence: .onTheWay, title: "Opening Calendar", detail: request, mic: true),
            Case(name: "05-clicking", mode: .working, presence: .clicking, title: "Pressing \u{201C}New event\u{201D}", detail: request, mic: true),
            Case(name: "06-typing", mode: .working, presence: .typing, title: "Typing into \u{201C}Title\u{201D}", detail: request, mic: true, level: 0),
            Case(name: "07-hearing", mode: .working, presence: .typing, title: "Typing into \u{201C}Title\u{201D}", detail: request, mic: true, level: 0.6, heard: "No, make it Sunday"),
            Case(name: "08-correction", mode: .working, presence: .correction, title: "Got it, Sunday instead", detail: "", mic: true,
                 fix: DesktopCapsule.Correction(struck: "Saturday", inserted: "Sunday", request: request)),
            Case(name: "09-paused", mode: .paused, presence: .paused, title: "Paused. You have the mouse", detail: request, mic: true),
            Case(name: "10-asking", mode: .asking, presence: .asking, title: "Send this to Nora?", detail: "Message: The harbour walk is on Sunday", countdown: 0.6),
            Case(name: "10b-paused-long", mode: .paused, presence: .paused, title: "Paused. You have the mouse", detail: request, mic: true, level: 0),
            Case(name: "11-finished", mode: .finished, presence: .finished, title: "Harbour walk is on Sunday", detail: ""),
            Case(name: "12-anything-else", mode: .finished, presence: .anythingElse, title: "Harbour walk is on Sunday", detail: "", mic: true, countdown: 0.5),
            Case(name: "13-failed", mode: .failed, presence: .failed, title: "I couldn't find the Send button", detail: "Nothing was sent"),
            Case(name: "14-steps", mode: .working, presence: .clicking, title: "Pressing \u{201C}Add butter\u{201D}", detail: "", step: "3 of 8: butter"),
            Case(name: "15-pay-question", mode: .asking, presence: .asking, title: "Pay \u{20AC}42.10 at shop.example?", detail: "", countdown: 0.6),
            Case(name: "16-stuck-continue", mode: .failed, presence: .failed, title: "Stuck at 4 of 8: butter",
                 detail: "I stopped at step 4 of 8: butter because 5 actions in a row changed nothing on screen. 3 of 8 done: milk, eggs, flour. Left: butter, sugar, salt, tea, rice. The last action was: Pressing \u{201C}Add butter\u{201D}. Say continue to go on from here.",
                 resumable: true),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for item in cases {
                let model = DesktopAgentPillModel()
                model.mode = item.mode
                model.presence = item.presence
                model.title = item.title
                model.detail = item.detail
                model.micOpen = item.mic
                model.level = item.level
                model.heard = item.heard
                model.correction = item.fix
                model.countdown = item.countdown
                model.canRetry = item.presence == .failed
                model.canResume = item.resumable
                model.step = item.step
                let view = HStack(alignment: .center, spacing: 14) {
                    DesktopLanternView(model: model)
                    DesktopAgentPillView(model: model)
                }
                .padding(20)
                .background(scheme == .dark ? Color(white: 0.2) : Color(red: 0.84, green: 0.89, blue: 0.87))
                .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                guard let image = renderer.cgImage else { return XCTFail("no image for \(item.name)") }
                let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                try data?.write(to: URL(fileURLWithPath: "\(folder)/\(item.name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }
}
