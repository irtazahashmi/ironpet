import SwiftUI
import UIKit
import XCTest
import IronPetKit
@testable import IronPetRemote

/// A `web` node on the phone: the HTML draws in a web view inside a card, as tall as its content.
@MainActor
final class DashboardWebTests: XCTestCase {
    private let html = """
        <h1 style="font-size:1.4rem;margin:0 0 .4rem">Release 1.8</h1>
        <p style="margin:0 0 .6rem">Three checks passed, one is <b>waiting</b>. <a href="https://ironpet.ai">Release notes</a></p>
        <table style="border-collapse:collapse;width:100%"><tr><td>Build</td><td>passed</td></tr><tr><td>Tests</td><td>passed</td></tr><tr><td>Sign</td><td>waiting</td></tr></table>
        """

    private func host(_ html: String, height: Double? = nil) -> (UIWindow, UIHostingController<AnyView>) {
        let node = DashboardNode(type: "column", children: [DashboardNode(type: "card", text: "Report", children: [DashboardNode(type: "web", html: html, height: height)])])
        let controller = UIHostingController(rootView: AnyView(DashboardNodeView(node: node) { _ in }.padding(16).background(Color(uiColor: .systemBackground))))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return (window, controller)
    }

    /// The height the hosted dashboard asks for, once the web view has reported its content height.
    private func settledHeight(_ controller: UIHostingController<AnyView>, above floor: CGFloat) async -> CGFloat {
        var height: CGFloat = 0
        for _ in 0..<60 {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            height = controller.sizeThatFits(in: CGSize(width: 390, height: 10_000)).height
            if height > floor { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return height
    }

    func testTheHTMLDrawsInACardAsTallAsItsContent() async throws {
        try await WebKitWarmUp.ready()
        let (window, controller) = host(html)
        let height = await settledHeight(controller, above: 170)
        XCTAssertGreaterThan(height, 170, "the web view never reported a height")
        XCTAssertLessThan(height, 450, "short content stays short")
        try? await Task.sleep(for: .milliseconds(500))
        let image = UIGraphicsImageRenderer(bounds: CGRect(x: 0, y: 0, width: 390, height: height)).image { _ in
            controller.view.drawHierarchy(in: CGRect(x: 0, y: 0, width: 390, height: height), afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "dashboard-web-phone"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let path = ProcessInfo.processInfo.environment["DASHBOARD_WEB_SHOT"], let data = image.pngData() {
            try data.write(to: URL(fileURLWithPath: path))
        }
        withExtendedLifetime(window) {}
    }

    func testTallContentStopsAtSixHundredPoints() async throws {
        try await WebKitWarmUp.ready()
        // The same card with an explicit 600 pt web view is the reference, so the card's own padding and title do not matter.
        let (referenceWindow, reference) = host(#"<div style="height:3000px">tall</div>"#, height: 600)
        let expected = await settledHeight(reference, above: 600)
        let (window, controller) = host(#"<div style="height:3000px">tall</div>"#)
        let height = await settledHeight(controller, above: 600)
        XCTAssertGreaterThan(expected, 600)
        XCTAssertEqual(height, expected, accuracy: 1, "tall content did not stop at 600 pt")
        withExtendedLifetime((window, referenceWindow)) {}
    }
}
