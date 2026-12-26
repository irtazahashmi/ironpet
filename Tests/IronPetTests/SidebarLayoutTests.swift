import XCTest
@testable import IronPet

@MainActor
final class SidebarLayoutTests: XCTestCase {
    private let all = IronPetSection.shown(chat: true, transcripts: true, automations: true)

    private func defaults() -> UserDefaults {
        makeTestDefaults("ironpet-sidebar-layout").defaults
    }

    func testTheDefaultLayoutKeepsTodaysOrder() {
        XCTAssertEqual(SidebarLayout().visible(all), all)
    }

    // S1
    func testDraggingInboxAboveAgentsSurvivesARestart() {
        let store = defaults()
        let model = IronPetWindowModel(defaults: store)
        model.moveRow(.inbox, before: .agents, in: all)
        let expected: [IronPetSection] = [.chat, .inbox, .agents, .alerts, .notifications, .transcripts, .screen, .actions, .automations, .memory, .timeline]
        XCTAssertEqual(model.sidebarRows(all), expected)
        XCTAssertEqual(IronPetWindowModel(defaults: store).sidebarRows(all), expected)
    }

    /// Dashboards are keyed by id, so a rename keeps the row where the user put it.
    func testARenamedDashboardKeepsItsPlaceInTheSidebarOrder() {
        let layout = SidebarLayout(dashboardOrder: ["b", "work", "a"])
        XCTAssertEqual(layout.orderedDashboards(["a", "work", "b"]), ["b", "work", "a"])
    }

    func testOnMoveOffsetsReorderTheVisibleRows() {
        var layout = SidebarLayout()
        layout.moveVisible(from: IndexSet(integer: 4), to: 1, in: all)
        XCTAssertEqual(layout.visible(all).prefix(3).map(\.self), [.chat, .inbox, .agents])
    }

    // S2
    func testHidingMemoryPersists() {
        let store = defaults()
        let model = IronPetWindowModel(defaults: store)
        model.setSectionHidden(.memory, true)
        XCTAssertFalse(model.sidebarRows(all).contains(.memory))
        XCTAssertFalse(IronPetWindowModel(defaults: store).sidebarRows(all).contains(.memory))
    }

    // S3
    func testShowingASectionAgainRestoresItsPlace() {
        var layout = SidebarLayout()
        layout.setHidden(.screen, true)
        layout.moveVisible(from: IndexSet(integer: 1), to: 3, in: all)
        layout.setHidden(.screen, false)
        let rows = layout.visible(all)
        XCTAssertEqual(rows.firstIndex(of: .screen), all.firstIndex(of: .screen))
        var plain = SidebarLayout()
        plain.setHidden(.memory, true)
        plain.setHidden(.memory, false)
        XCTAssertEqual(plain.visible(all), all)
    }

    // S3 of #1225: the Today page is gone, so a saved order or hidden list that names it must not disturb the other rows.
    func testASavedLayoutThatNamesTheRemovedTodaySectionKeepsTheOtherRows() {
        let saved: [String] = ["chat", "inbox", "today", "agents", "alerts"]
        let layout = SidebarLayout(order: saved, hidden: ["today", "screen"])
        let expected: [IronPetSection] = [.chat, .inbox, .agents, .alerts, .notifications, .transcripts, .actions, .automations, .memory, .timeline]
        XCTAssertEqual(layout.visible(all), expected)
        XCTAssertEqual(layout.arranged(all).prefix(4).map(\.self), [.chat, .inbox, .agents, .alerts])
        XCTAssertEqual(Set(layout.arranged(all)), Set(all), "arranged lists every section; a hidden `today` hides nothing else")
        let onlyToday = SidebarLayout(order: saved, hidden: ["today"])
        XCTAssertEqual(onlyToday.visible(all), onlyToday.arranged(all), "a hidden list naming only `today` hides nothing")
    }

    func testTheSavedStateInDefaultsThatNamesTodayLoadsTheSameWay() {
        let store = defaults()
        store.set(["chat", "inbox", "today", "agents"], forKey: SidebarLayout.orderKey)
        store.set(["today"], forKey: SidebarLayout.hiddenKey)
        let rows = IronPetWindowModel(defaults: store).sidebarRows(all)
        XCTAssertEqual(rows.prefix(3).map(\.self), [.chat, .inbox, .agents])
        XCTAssertEqual(Set(rows), Set(all))
    }

    // S4
    func testChatCannotBeHidden() {
        var layout = SidebarLayout(order: [], hidden: ["chat"])
        XCTAssertFalse(layout.isHidden(.chat))
        layout.setHidden(.chat, true)
        XCTAssertTrue(layout.visible(all).contains(.chat))
        let model = IronPetWindowModel(defaults: defaults())
        model.setSectionHidden(.chat, true)
        XCTAssertEqual(model.sidebarRows(all).first, .chat)
    }

    // S5
    func testShortcutsFollowTheVisibleRows() {
        var layout = SidebarLayout()
        layout.setHidden(.agents, true)
        let rows = layout.visible(all)
        XCTAssertEqual(IronPetSection.forShortcut("2", in: rows), .alerts)
        XCTAssertFalse((1...9).contains { IronPetSection.forShortcut("\($0)", in: rows) == .agents })
        XCTAssertNil(IronPetSection.agents.shortcutLabel(in: rows))
    }

    // S6
    func testANotificationOpensAHiddenSection() {
        let model = IronPetWindowModel(defaults: defaults())
        model.setSectionHidden(.notifications, true)
        model.openNotification("n1")
        XCTAssertEqual(model.section, .notifications)
        XCTAssertEqual(model.focusNotification, "n1")
        XCTAssertFalse(model.sidebarRows(all).contains(.notifications))
    }

    func testALinkToAHiddenInboxStillOpensIt() {
        let model = IronPetWindowModel(defaults: defaults())
        model.setSectionHidden(.inbox, true)
        model.section = .inbox
        XCTAssertEqual(model.section, .inbox)
        XCTAssertFalse(model.sidebarRows(all).contains(.inbox))
    }

    // S7
    func testTheTipShowsTheShortcutOfTheNewPosition() {
        var layout = SidebarLayout()
        layout.move(.inbox, before: .agents, in: all)
        let rows = layout.visible(all)
        XCTAssertEqual(IronPetSection.inbox.hint(in: rows), "Inbox (⌘2)")
        XCTAssertEqual(IronPetSection.agents.hint(in: rows), "Agents (⌘3)")
    }

    func testANewSectionIsAppendedAndAGoneIdIsDropped() {
        let layout = SidebarLayout(order: ["gone", "memory", "chat", "chat"], hidden: ["gone"])
        let rows = layout.visible(all)
        XCTAssertEqual(rows.first, .memory)
        XCTAssertEqual(Set(rows), Set(all))
        XCTAssertEqual(rows.count, all.count)
        XCTAssertEqual(rows.last, .timeline)
    }

    func testMovingKeepsHiddenSectionsInTheirSlots() {
        var layout = SidebarLayout()
        layout.setHidden(.alerts, true)
        layout.move(.inbox, before: .agents, in: all)
        layout.setHidden(.alerts, false)
        XCTAssertEqual(layout.visible(all).prefix(5).map(\.self), [.chat, .inbox, .alerts, .agents, .notifications])
    }
}

@MainActor
final class DashboardOrderTests: XCTestCase {
    private func defaults() -> UserDefaults {
        makeTestDefaults("ironpet-dashboard-order").defaults
    }

    // S3
    func testDraggingCAboveASurvivesARestart() {
        let store = defaults()
        let model = IronPetWindowModel(defaults: store)
        model.moveDashboard("c", before: "a", in: ["a", "b", "c"])
        XCTAssertEqual(model.layout.orderedDashboards(["a", "b", "c"]), ["c", "a", "b"])
        XCTAssertEqual(IronPetWindowModel(defaults: store).layout.orderedDashboards(["a", "b", "c"]), ["c", "a", "b"])
    }

    func testOnMoveOffsetsReorderDashboards() {
        var layout = SidebarLayout()
        layout.moveDashboards(from: IndexSet(integer: 2), to: 0, in: ["a", "b", "c"])
        XCTAssertEqual(layout.orderedDashboards(["a", "b", "c"]), ["c", "a", "b"])
    }

    // S4
    func testANewDashboardGoesLastAndADeletedOneKeepsTheRestInOrder() {
        var layout = SidebarLayout()
        layout.moveDashboard("c", before: "a", in: ["a", "b", "c"])
        XCTAssertEqual(layout.orderedDashboards(["a", "b", "c", "d"]), ["c", "a", "b", "d"])
        XCTAssertEqual(layout.orderedDashboards(["a", "c", "d"]), ["c", "a", "d"])
    }

    func testASavedOrderWithoutDashboardsStillLoads() {
        let store = defaults()
        store.set(["chat", "inbox"], forKey: SidebarLayout.orderKey)
        XCTAssertEqual(SidebarLayout(defaults: store).orderedDashboards(["x", "y"]), ["x", "y"])
    }
}

@MainActor
final class DashboardOrderPruneTests: XCTestCase {
    // S4
    func testADeletedDashboardLeavesTheSavedOrderAndStaysGoneAfterARestart() {
        let store = makeTestDefaults("ironpet-dashboard-prune").defaults
        let model = IronPetWindowModel(defaults: store)
        model.moveDashboard("c", before: "a", in: ["a", "b", "c"])
        model.forgetDashboards(["b"])
        XCTAssertEqual(model.layout.dashboardOrder, ["c", "a"])
        XCTAssertEqual(IronPetWindowModel(defaults: store).layout.dashboardOrder, ["c", "a"])
        // A new dashboard that reuses the id goes last, not into the old place.
        XCTAssertEqual(model.layout.orderedDashboards(["a", "c", "b"]), ["c", "a", "b"])
    }
}
