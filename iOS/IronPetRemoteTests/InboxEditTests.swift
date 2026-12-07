import IronPetKit
import XCTest
@testable import IronPetRemote

/// The phone's Inbox form, over a Mac (remote) and over the phone's own database (standalone) (#701).
@MainActor
final class RemoteInboxEditTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDown() async throws { server.stop() }

    private func makeModel() -> InboxModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        return InboxModel(client: client, events: EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))),
                          onUnauthorized: {})
    }

    // S1p, remote
    func testAddingATaskShowsItWithItsTitleDescriptionDueDateAndLabel() async {
        let model = makeModel()
        await model.reload()
        let error = await model.save(InboxForm(title: "Book the MOT", notes: "Winter tyres", due: "2026-12-24", labels: ["car"]), editing: nil)
        XCTAssertNil(error)
        let item = model.items.first { $0.title == "Book the MOT" }
        XCTAssertEqual([item?.notes, item?.due], ["Winter tyres", "2026-12-24"])
        XCTAssertEqual(item?.labels, ["car"])
    }

    // S3p, remote
    func testClearingTheDueDateLeavesNone() async throws {
        let model = makeModel()
        await model.reload()
        let added = await model.save(InboxForm(title: "Pay rent", due: "2026-12-01"), editing: nil)
        XCTAssertNil(added)
        let item = try XCTUnwrap(model.items.first { $0.title == "Pay rent" })
        var form = item.form
        form.due = nil
        let saved = await model.save(form, editing: item)
        XCTAssertNil(saved)
        XCTAssertNil(model.items.first { $0.id == item.id }?.due)
    }

    // S7p, remote: the form is checked before anything is sent.
    func testABlankTitleIsRefusedWithoutAskingTheMac() async {
        let model = makeModel()
        await model.reload()
        let before = server.requests.count
        let text = await model.save(InboxForm(title: "   "), editing: nil)
        XCTAssertEqual(text, "The title is empty.")
        XCTAssertEqual(server.requests.count, before)
        XCTAssertFalse(InboxForm().canSave)
    }

    // S4p, remote
    func testTheFilterShowsOnlyTheItemsWithOneLabelAndResetsWhenNoneHasIt() async throws {
        let model = makeModel()
        await model.reload()
        _ = await model.save(InboxForm(title: "MOT", labels: ["car"]), editing: nil)
        _ = await model.save(InboxForm(title: "Boiler", labels: ["home"]), editing: nil)
        XCTAssertEqual(model.labelsInUse, ["car", "home"])
        model.labelFilter = "car"
        XCTAssertEqual(model.shownItems.map(\.title), ["MOT"])
        let boiler = try XCTUnwrap(model.items.first { $0.title == "Boiler" })
        let mot = try XCTUnwrap(model.items.first { $0.title == "MOT" })
        var form = mot.form
        form.removeLabel("car")
        _ = await model.save(form, editing: mot)
        await model.reload()
        XCTAssertNil(model.labelFilter, "no item has the label any more")
        XCTAssertEqual(Set(model.shownItems.map(\.id)), Set(model.items.map(\.id)))
        XCTAssertNotNil(boiler)
    }

    func testAnItemTheMacNoLongerHasSaysSoAndLeavesTheFormOpen() async {
        let model = makeModel()
        await model.reload()
        let gone = RemoteSuggestion(id: "gone", title: "Old")
        let text = await model.save(gone.form, editing: gone)
        XCTAssertNotNil(text)
        XCTAssertNil(model.errorMessage, "the form shows it, not the screen's alert")
    }
}
