import IronPetKit
import XCTest

/// The Memory screen behind the More tab, against the mock Mac.
final class MemoryUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
        app.launchArguments = ["--reset-credentials"]
    }

    override func tearDown() { server.stop() }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func openMemory() {
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.appears(timeout: 20))
        more.tap()
        let row = app.buttons["more-memory"]
        XCTAssertTrue(row.appears(timeout: 10))
        row.tap()
    }

    /// The Memory screen reads the pages the first sync brought to the phone. The chip filters are unit tests of `LocalMemorySource`.
    private func row(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'memory-row-' AND label CONTAINS %@", name)).firstMatch
    }

    func testBrowseAndOpenASyncedPage() {
        server.syncLog.addMemoryPage(id: "e-project", type: "project", name: "IronPet launch", ref: "page_4e91b0")
        server.syncLog.addMemoryPage(id: "e-maya", type: "person", name: "Maya Chen", ref: "page_9594cc")
        openMemory()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'memory-row-'"))
        XCTAssertTrue(rows.firstMatch.appears(timeout: 20), "the server's pages are listed")
        // The server answers, so the list is the server's own pages. The cached copy shows only when it does not (`OfflineUITests`).
        XCTAssertTrue(row("Lighthouse").appears(timeout: 10))
        XCTAssertTrue(row("Maya Chen").appears(timeout: 10))
        XCTAssertFalse(app.staticTexts["memory-count"].exists, "the list shows no count label")
        attach("memory-list")
        app.buttons["memory-add"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["memory-note-form"].appears(timeout: 10), "Add opens the note form")
        XCTAssertFalse(app.buttons["memory-note-save"].isEnabled, "Save waits for a title and a note")
        attach("memory-add-note")
        app.buttons["memory-note-cancel"].tap()
        XCTAssertTrue(app.buttons["memory-add"].appears(timeout: 10), "Cancel returns to the list")
        XCTAssertTrue(row("Lighthouse").appears(timeout: 10))
        row("Lighthouse").tap()
        XCTAssertTrue(app.navigationBars["Memory"].vanishes(timeout: 10), "the page opens over the list")
        attach("memory-page")
    }
}
