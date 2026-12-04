import AppKit
@testable import IronPetKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class TextSizeTests: XCTestCase {
    private func settings(_ size: String = Config.Window.defaultTextSize) -> SettingsAPI {
        var config = Config()
        config.window.textSize = size
        return SettingsAPI(store: ConfigStore(memory: config))
    }

    func testMenuActionsStepAndValidateAcrossAllPresets() {
        let api = settings()
        XCTAssertEqual(TextSizeMenu.current(api), .medium)
        XCTAssertTrue(TextSizeMenu.canIncrease(api))
        XCTAssertTrue(TextSizeMenu.canDecrease(api))
        XCTAssertFalse(TextSizeMenu.canReset(api))
        XCTAssertFalse(TextSizeMenu.reset(api))

        XCTAssertTrue(TextSizeMenu.increase(api))
        XCTAssertEqual(TextSizeMenu.current(api), .large)
        XCTAssertTrue(TextSizeMenu.canReset(api))

        XCTAssertTrue(TextSizeMenu.increase(api))
        XCTAssertEqual(TextSizeMenu.current(api), .extraLarge)
        XCTAssertFalse(TextSizeMenu.canIncrease(api))
        XCTAssertFalse(TextSizeMenu.increase(api))

        XCTAssertTrue(TextSizeMenu.reset(api))
        XCTAssertEqual(TextSizeMenu.current(api), .medium)
        XCTAssertFalse(TextSizeMenu.canReset(api))

        XCTAssertTrue(TextSizeMenu.decrease(api))
        XCTAssertEqual(TextSizeMenu.current(api), .small)
        XCTAssertFalse(TextSizeMenu.canDecrease(api))
        XCTAssertFalse(TextSizeMenu.decrease(api))
        XCTAssertTrue(TextSizeMenu.canReset(api))
    }

    func testViewMenuItemsHaveStandardTitlesAndShortcuts() {
        final class DummyTarget: NSObject {
            @objc func bigger(_ sender: Any?) {}
            @objc func smaller(_ sender: Any?) {}
            @objc func actual(_ sender: Any?) {}
        }
        let target = DummyTarget()
        let items = TextSizeMenu.makeItems(
            target: target,
            bigger: #selector(DummyTarget.bigger(_:)),
            smaller: #selector(DummyTarget.smaller(_:)),
            actualSize: #selector(DummyTarget.actual(_:))
        )
        XCTAssertEqual(items.map(\.title), ["Make Text Bigger", "Make Text Smaller", "Actual Size"])
        XCTAssertEqual(items.map(\.keyEquivalent), ["+", "-", "0"])
        for item in items {
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
            XCTAssertTrue(item.target === target)
        }
    }

    func testUnshiftedCommandEqualsIncreasesTextSizeInPanel() {
        let api = settings("medium")
        let panel = IronPetPanel(model: IronPetWindowModel(), session: nil, content: EmptyView())
        XCTAssertFalse(panel.runTextSizeShortcut(flags: [], characters: "=", settings: api))
        XCTAssertFalse(panel.runTextSizeShortcut(flags: [.command, .shift], characters: "=", settings: api))
        XCTAssertFalse(panel.runTextSizeShortcut(flags: .command, characters: "0", settings: api))
        XCTAssertEqual(TextSizeMenu.current(api), .medium)

        XCTAssertTrue(panel.runTextSizeShortcut(flags: .command, characters: "=", settings: api))
        XCTAssertEqual(TextSizeMenu.current(api), .large)
        XCTAssertTrue(panel.runTextSizeShortcut(flags: .command, characters: "=", settings: api))
        XCTAssertEqual(TextSizeMenu.current(api), .extraLarge)
        // Still consumes the key at the upper bound so '=' is not typed into the composer.
        XCTAssertTrue(panel.runTextSizeShortcut(flags: .command, characters: "=", settings: api))
        XCTAssertEqual(TextSizeMenu.current(api), .extraLarge)
    }

    func testPageHeaderKeepsFixedHeightAcrossAllTextSizes() {
        for preset in Config.Window.TextSize.allCases {
            var frames = PageHeaderFrames()
            let view = PageHeader(title: "Inbox") { EmptyView() }
                .environment(\.textScale, CGFloat(preset.scale))
                .onPreferenceChange(PageHeaderFrames.self) { frames = $0 }
                .frame(width: 600, height: 100)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 600, height: 100)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(frames.header?.height ?? 0, PageHeaderMetrics.height, accuracy: 0.5,
                           "Header height drifted at \(preset.rawValue)")
        }
    }
}
