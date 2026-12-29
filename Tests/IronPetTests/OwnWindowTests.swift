import AppKit
import IronPetMacServer
import XCTest
@testable import IronPet
@testable import IronPetCore

/// Part AS (S449, S450): which ironpet windows take the mouse, and the registry the helper reads their roles from.
@MainActor
final class OwnWindowTests: XCTestCase {
    func testTheMarkerOverlayIgnoresTheMouseInEveryState() async {
        let marker = DesktopMarker()
        addTeardownBlock { @MainActor in marker.hide() }
        marker.setFlame(at: CGPoint(x: 400, y: 400))
        marker.setStatus("Listening")
        XCTAssertEqual(marker.panel?.ignoresMouseEvents, true, "after the label shows")
        marker.show(DesktopHighlight(shape: .ring(DesktopPoint(x: 100, y: 100)), label: "Click", effect: .click, landing: DesktopPoint(x: 100, y: 100)))
        XCTAssertEqual(marker.panel?.ignoresMouseEvents, true, "while an outline shows")
        marker.setFlame(at: CGPoint(x: 500, y: 500))
        XCTAssertEqual(marker.panel?.ignoresMouseEvents, true, "after the flame moved")
        marker.hide()
        marker.setStatus(nil)
        XCTAssertEqual(marker.panel?.ignoresMouseEvents, true, "after it hid")
    }

    func testThePetPanelIgnoresTheMouseWhileTheHelpersPointerEventsRunAndTakesItBack() async {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        XCTAssertFalse(panel.ignoresMouseEvents)
        PetController.applyPointerBusy(true, to: panel)
        XCTAssertTrue(panel.ignoresMouseEvents)
        PetController.applyPointerBusy(false, to: panel)
        XCTAssertFalse(panel.ignoresMouseEvents)
    }

    func testThePetFollowsThePointerBusyNotification() async {
        let pet = PetController(store: SessionStore(), signals: SignalStore())
        XCTAssertFalse(pet.panel.ignoresMouseEvents)
        NotificationCenter.default.post(name: .desktopPointerBusyChanged, object: true)
        let busy = expectation(description: "ignoring")
        DispatchQueue.main.async { busy.fulfill() }
        await fulfillment(of: [busy], timeout: 2)
        XCTAssertTrue(pet.panel.ignoresMouseEvents, "a posted click under the pet reaches the app below")
        NotificationCenter.default.post(name: .desktopPointerBusyChanged, object: false)
        let idle = expectation(description: "taking the mouse")
        DispatchQueue.main.async { idle.fulfill() }
        await fulfillment(of: [idle], timeout: 2)
        XCTAssertFalse(pet.panel.ignoresMouseEvents)
    }

    func testTheRegistryGivesTheRolesByWindowNumberAndHidesOnlyCoveringWindows() async throws {
        let registry = OwnWindowRegistry()
        let chat = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let pet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 50, height: 50), styleMask: [.borderless], backing: .buffered, defer: false)
        try XCTSkipIf(chat.windowNumber <= 0 || pet.windowNumber <= 0, "no window server in this run")
        var hidden = 0
        registry.register(chat, name: "IronPet window", role: .covering, hide: { hidden += 1 })
        registry.register(pet, name: "pet", role: .passThrough)
        let known = registry.windows()
        XCTAssertEqual(known.first { $0.number == UInt32(chat.windowNumber) }?.role, .covering)
        XCTAssertEqual(known.first { $0.number == UInt32(pet.windowNumber) }?.role, .passThrough)
        XCTAssertTrue(registry.hide(number: UInt32(chat.windowNumber)))
        XCTAssertEqual(hidden, 1)
        XCTAssertFalse(registry.hide(number: UInt32(pet.windowNumber)), "a pass-through window is never hidden by the helper")
        XCTAssertEqual(hidden, 1)
    }

    /// Bench round 14, test 17: a click_at under the task chip stopped the task, because the chip registered as pass-through and was
    /// never hidden. It registers as a covering window with a hide of its own, and its x still closes the task.
    func testTheTaskChipIsACoveringWindowThatHidesItself() async {
        XCTAssertEqual(DesktopCardPanel.chipRole, .covering)
        var closed = 0
        let chip = DesktopCardPanel(model: DesktopAvatarModel(), onClose: { closed += 1 }, role: DesktopCardPanel.chipRole)
        chip.panel.orderFrontRegardless()
        addTeardownBlock { @MainActor in chip.hide() }
        let entry = OwnWindowRegistry.shared.windows().first { $0.number == UInt32(chip.panel.windowNumber) }
        XCTAssertEqual(entry?.role, .covering)
        XCTAssertTrue(OwnWindowRegistry.shared.hide(number: UInt32(chip.panel.windowNumber)))
        XCTAssertFalse(chip.panel.isVisible, "hidden before the click lands")
        XCTAssertEqual(closed, 0)
    }
}
