import XCTest
@testable import IronPet
@testable import IronPetCore

/// S59: `DesktopService.pixelPrint(app:)` applies the picture rules of `desktop_screenshot`.
@MainActor
final class DesktopChangeServiceTests: XCTestCase {

    private func service(_ ax: FakeAX) -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in false }
        deps.settle = { _ in }
        return DesktopService(deps)
    }

    func testItReturnsTheFakesPrintWhenThePictureRulesAllowIt() async {
        let ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Board")))
        ax.recording = true
        ax.print = DesktopPixelPrint(width: 32, height: 32, cells: [UInt8](repeating: 9, count: 1024))
        let print = await service(ax).pixelPrint(app: "Notes")
        XCTAssertEqual(print, ax.print)
        XCTAssertEqual(ax.printCalls, 1)
    }

    func testWithoutScreenRecordingItIsNil() async {
        let ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Board")))
        ax.recording = false
        ax.print = DesktopPixelPrint(width: 32, height: 32, cells: [UInt8](repeating: 9, count: 1024))
        let print = await service(ax).pixelPrint(app: "Notes")
        XCTAssertNil(print)
        XCTAssertEqual(ax.printCalls, 0)
    }

    func testARefusedWindowIsNilAndTheFakeIsNeverAsked() async {
        let ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Vault")))
        ax.recording = true
        ax.print = DesktopPixelPrint(width: 32, height: 32, cells: [UInt8](repeating: 9, count: 1024))
        let privacy = CapturePrivacy()
        privacy.setExcluded(["com.example.notes"])
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in false }
        deps.settle = { _ in }
        let print = await DesktopService(deps).pixelPrint(app: "Notes")
        XCTAssertNil(print)
        XCTAssertEqual(ax.printCalls, 0)
    }
}
