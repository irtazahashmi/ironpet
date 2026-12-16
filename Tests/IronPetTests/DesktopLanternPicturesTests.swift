import SwiftUI
import XCTest
import IronPetCore
@testable import IronPet

/// Renders every state of the Lantern look, light and dark, offscreen with ImageRenderer (no window is opened). Runs only when
/// IRONPET_V4_PICTURES names a folder.
@MainActor
final class DesktopLanternPicturesTests: XCTestCase {
    func testRenderStatePictures() throws {
        guard let folder = ProcessInfo.processInfo.environment["IRONPET_V4_PICTURES"] else { throw XCTSkip("set IRONPET_V4_PICTURES to render") }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        struct Case { var name: String; var mode: DesktopAgentPillModel.Mode; var presence: DesktopPresence; var title: String; var detail: String
            var mic = false; var level = 0.0; var heard = ""; var fix: DesktopCapsule.Correction?; var countdown: Double? }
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
                 fix: DesktopCapsule.Correction(struck: "Saturday", inserted: "Sunday")),
            Case(name: "09-paused", mode: .paused, presence: .paused, title: "Paused. You have the mouse", detail: request, mic: true),
            Case(name: "10-asking", mode: .asking, presence: .asking, title: "Send this to Nora?", detail: "Message: The harbour walk is on Sunday", countdown: 0.6),
            Case(name: "11-finished", mode: .finished, presence: .finished, title: "Harbour walk is on Sunday", detail: ""),
            Case(name: "12-anything-else", mode: .finished, presence: .anythingElse, title: "Harbour walk is on Sunday", detail: "", mic: true, countdown: 0.5),
            Case(name: "13-failed", mode: .failed, presence: .failed, title: "I couldn't find the Send button", detail: "Nothing was sent"),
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
