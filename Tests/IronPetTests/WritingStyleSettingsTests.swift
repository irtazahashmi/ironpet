import XCTest
@testable import IronPet
@testable import IronPetCore

/// Settings → Writing style: what the page lists and what its switch, Add rule, edit and delete store, through `WritingStyleAPI`.
@MainActor
final class WritingStyleSettingsTests: XCTestCase {
    private var folder: URL!
    private var store: WritingStyleStore!
    private var api: WritingStyleAPI!
    private let slack = WritingRuleScope.app(bundleId: "com.tinyspeck.slackmacgap")
    private let mail = WritingRuleScope.website("mail.example.com")

    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("writing-settings-\(UUID().uuidString)")
        store = WritingStyleStore(file: folder.appendingPathComponent("writing-style.json"))
        api = WritingStyleAPI(store: store)
        try api.add(AddWritingRuleRequest(text: "Write in English", scope: .all))
        try api.add(AddWritingRuleRequest(text: "No greeting", scope: slack, scopeName: "Slack", source: .sent))
        try api.add(AddWritingRuleRequest(text: "Sign with Alex", scope: mail, source: .sent))
        try api.add(AddWritingRuleRequest(text: "Short lines", scope: slack, scopeName: "Slack", source: .edits))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    func testFilteringBySlackShowsTheSlackAndAllAppsRulesAndTheCountMatches() {
        let model = WritingStyleSettingsModel(api: api)
        XCTAssertEqual(model.listed.count, 4)
        model.filter = slack
        XCTAssertEqual(model.listed.map(\.text), ["No greeting", "Short lines", "Write in English"])
        XCTAssertEqual(Set(model.choices.map(\.name)), ["Slack", "mail.example.com"])
    }

    func testTurningARuleOffStoresItDisabled() throws {
        let model = WritingStyleSettingsModel(api: api)
        let rule = try XCTUnwrap(model.rules.first { $0.text == "No greeting" })
        model.setEnabled(rule, false)
        XCTAssertEqual(try api.get(rule.id).enabled, false)
        XCTAssertEqual(model.rules.first { $0.id == rule.id }?.enabled, false)
        XCTAssertEqual(api.enabledRules(for: slack).map(\.text), ["Short lines", "Write in English"])
    }

    func testAddingARuleForAllAppsStoresAUserRule() throws {
        let model = WritingStyleSettingsModel(api: api)
        XCTAssertTrue(model.add(text: "Write in English with colleagues", scope: .all, name: nil))
        let added = try XCTUnwrap(api.list().first { $0.text == "Write in English with colleagues" })
        XCTAssertEqual(added.scope, .all)
        XCTAssertEqual(added.source, .user)
        XCTAssertTrue(model.listed.contains { $0.id == added.id })
    }

    func testAddingADuplicateShowsTheAPIsMessageAndAddsNothing() {
        let model = WritingStyleSettingsModel(api: api)
        XCTAssertFalse(model.add(text: "no greeting.", scope: slack, name: "Slack"))
        XCTAssertNotNil(model.message)
        XCTAssertEqual(api.list().count, 4)
    }

    func testEditKeepsTheTextAndMarksItEditedAndEmptyTextChangesNothing() throws {
        let model = WritingStyleSettingsModel(api: api)
        let rule = try XCTUnwrap(model.rules.first { $0.text == "Sign with Alex" })
        XCTAssertFalse(model.edit(rule, text: "  "))
        XCTAssertTrue(model.edit(rule, text: "Sign with Alex, no title"))
        let saved = try api.get(rule.id)
        XCTAssertEqual(saved.text, "Sign with Alex, no title")
        XCTAssertTrue(saved.edited)
    }

    func testDeleteRemovesTheRuleAndRemembersIt() throws {
        let model = WritingStyleSettingsModel(api: api)
        let rule = try XCTUnwrap(model.rules.first { $0.text == "No greeting" })
        model.delete(rule)
        XCTAssertFalse(model.rules.contains { $0.id == rule.id })
        XCTAssertTrue(api.isDeleted("No greeting", scope: slack))
    }

    func testAddingFromAFilterWhoseLastRuleWentAwayKeepsTheAppsName() throws {
        api.sentScopes = { [WritingScopeOption(scope: self.slack, name: "Slack")] }
        let model = WritingStyleSettingsModel(api: api)
        model.filter = slack
        for rule in model.rules where rule.scope == slack { model.delete(rule) }
        XCTAssertEqual(model.choices.first { $0.scope == slack }?.name, "Slack")
        XCTAssertTrue(model.add(text: "Lowercase is fine", scope: slack, name: "com.tinyspeck.slackmacgap"))
        XCTAssertNil(api.list().first { $0.text == "Lowercase is fine" }?.scopeName, "a bundle id is not stored as the name")
    }

    private let textEdit = WritingRuleScope.app(bundleId: "com.apple.TextEdit")

    func testFilterListsOnlyAppsAndWebsitesWithRulesWhileAddRuleListsEverySentApp() {
        api.sentScopes = { [WritingScopeOption(scope: self.textEdit, name: "TextEdit")] }
        let model = WritingStyleSettingsModel(api: api)
        XCTAssertEqual(Set(model.filterChoices.map(\.name)), ["Slack", "mail.example.com"])
        XCTAssertEqual(Set(model.choices.map(\.name)), ["Slack", "mail.example.com", "TextEdit"])
    }

    func testAnAppWithOnlyASwitchedOffRuleIsInTheFilter() throws {
        try api.add(AddWritingRuleRequest(text: "Keep it short", scope: textEdit, scopeName: "TextEdit", source: .sent))
        let model = WritingStyleSettingsModel(api: api)
        let rule = try XCTUnwrap(model.rules.first { $0.scope == textEdit })
        model.setEnabled(rule, false)
        XCTAssertTrue(model.filterChoices.contains { $0.scope == textEdit })
    }

    func testFilteredAppStaysInTheFilterAfterItsLastRuleIsDeletedUntilAnotherIsPicked() {
        let model = WritingStyleSettingsModel(api: api)
        model.filter = slack
        for rule in model.rules where rule.scope == slack { model.delete(rule) }
        XCTAssertEqual(model.filter, slack)
        XCTAssertTrue(model.filterChoices.contains { $0.scope == slack })
        model.filter = mail
        XCTAssertFalse(model.filterChoices.contains { $0.scope == slack })
    }
}
