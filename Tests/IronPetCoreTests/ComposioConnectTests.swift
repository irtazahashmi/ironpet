@testable import IronPetKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore

/// The Connect apps screen's scenarios S1 to S9 for the account, the catalogue and the screen model. The network is a fake
/// `COMPOSIO_MANAGE_CONNECTIONS` that keeps accounts per app. Nothing here calls Composio, and every email and id is made up.
@MainActor
final class ComposioConnectTests: XCTestCase {
    /// A Composio MCP server that keeps the active accounts of each app and records every toolkit object it was sent.
    private final class FakeServer: @unchecked Sendable { // everything is touched only under `lock`.
        struct Sent: Equatable { var tool: String; var item: [String: String] }
        private let lock = NSLock()
        private var accounts: [String: [(id: String, email: String)]] = [:]
        private var sent: [Sent] = []
        private var failRemove = false
        private var removeAnswer = #"{"successful":true}"#
        private var activateAfterLists: Int?
        private var activateSlug = ""
        private var lists = 0

        var calls: [Sent] { lock.withLock { sent } }
        func activate(_ slug: String, _ id: String, _ email: String) { lock.withLock { accounts[slug, default: []].append((id, email)) } }
        func failRemoves(_ answer: String? = nil) { lock.withLock { failRemove = answer == nil; if let answer { removeAnswer = answer } } }
        /// The app becomes connected at the `count`th list call, as when the user approves in the browser.
        func approve(_ slug: String, afterLists count: Int) { lock.withLock { activateSlug = slug; activateAfterLists = count } }
        func listCount(of slug: String) -> Int { lock.withLock { sent.filter { $0.item["action"] == "list" && $0.item["name"] == slug }.count } }

        func transport() -> ComposioOAuth.Transport {
            { [self] request in
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                func reply(_ result: [String: Any]) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200) }
                guard body["method"] as? String == "tools/call" else { return reply([:]) }
                let params = body["params"] as? [String: Any] ?? [:]
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let tool = params["name"] as? String ?? ""
                return lock.withLock {
                    var results: [String: Any] = [:]
                    for raw in arguments["toolkits"] as? [Any] ?? [] {
                        let item = (raw as? [String: Any]) ?? ["name": raw, "action": "add"]
                        guard let slug = item["name"] as? String else { continue }
                        let action = item["action"] as? String ?? "add"
                        sent.append(Sent(tool: tool, item: item.compactMapValues { $0 as? String }))
                        switch action {
                        case "list":
                            lists += 1
                            if let count = activateAfterLists, lists >= count, slug == activateSlug, accounts[slug, default: []].isEmpty {
                                accounts[slug] = [("\(slug)_test1", "person@example.com")]
                            }
                            let list = accounts[slug] ?? []
                            results[slug] = ["toolkit": slug, "status": list.isEmpty ? "initiated" : "active",
                                             "accounts": list.map { ["id": $0.id, "status": "active", "is_default": true, "user_info": ["email": $0.email], "account_type": "PRIVATE"] as [String: Any] }]
                        case "remove":
                            if failRemove { return reply(["content": [["type": "text", "text": "remove failed"]], "isError": true]) }
                            if removeAnswer != #"{"successful":true}"# { return reply(["content": [["type": "text", "text": removeAnswer]], "isError": false]) }
                            let id = item["account_id"] as? String
                            accounts[slug]?.removeAll { $0.id == id }
                            results[slug] = ["successful": true]
                        default:
                            results[slug] = ["toolkit": slug, "status": "initiated", "redirect_url": "https://connect.composio.dev/link/lk_\(slug)"]
                        }
                    }
                    let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["data": ["results": results]])) ?? Data(), as: UTF8.self)
                    return reply(["content": [["type": "text", "text": text]], "isError": false])
                }
            }
        }
    }

    private let server = FakeServer()

    private func signedIn(known: ComposioKnownApps = ComposioKnownApps()) -> ComposioAPI {
        let store = ComposioCredentialStore(store: InMemorySecretStore())
        store.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        return ComposioAPI(store: store, transport: server.transport(), known: known)
    }

    private func item(_ name: String, _ action: String, id: String? = nil) -> FakeServer.Sent {
        FakeServer.Sent(tool: "COMPOSIO_MANAGE_CONNECTIONS", item: ["name": name, "action": action].merging(id.map { ["account_id": $0] } ?? [:]) { $1 })
    }

    // MARK: S1 connect

    func testConnectListsThenAddsForThatAppOnlyAndTheReCheckShowsItConnected() async throws {
        let composio = signedIn()
        let result = try await composio.connect("gmail")
        XCTAssertEqual(result, .link(URL(string: "https://connect.composio.dev/link/lk_gmail")!))
        XCTAssertEqual(server.calls, [item("gmail", "list"), item("gmail", "add")], "list as {name, action}, then add for this one slug")
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, false)
        // The user approves in the browser, and ironpet is active again.
        server.activate("gmail", "gmail_test1", "person@example.com")
        let row = await composio.recheck("gmail")
        XCTAssertEqual(row?.connected, true)
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true, "no restart")
        XCTAssertEqual(server.calls.suffix(1), [item("gmail", "list")], "a re-check only lists")
        XCTAssertTrue(composio.isSignedIn, "the credential the agents' proxy passes through is still there")
        let passthrough = try await composio.mcpRequest("tools/call", ["name": "COMPOSIO_SEARCH_TOOLS", "arguments": [String: Any]()])
        XCTAssertNotNil(passthrough["result"])
    }

    func testAPollShowsTheAppConnectedOnceComposioReportsItActive() async throws {
        let composio = signedIn()
        _ = try await composio.connect("gmail")
        server.approve("gmail", afterLists: 4)
        let connected = await composio.watchConnection("gmail", every: .milliseconds(5), for: .seconds(5))
        XCTAssertTrue(connected)
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true)
        XCTAssertFalse(server.calls.contains(item("gmail", "add")) && server.calls.filter { $0 == item("gmail", "add") }.count > 1, "polling never adds")
    }

    func testAnAppThatNeverConnectsEndsThePollAtTheTimeout() async throws {
        let composio = signedIn()
        let connected = await composio.watchConnection("gmail", every: .milliseconds(5), for: .milliseconds(60))
        XCTAssertFalse(connected)
    }

    func testConnectOnAnAlreadyConnectedAppOpensNothingAndAddsNothing() async throws {
        server.activate("gmail", "gmail_test1", "person@example.com")
        let composio = signedIn()
        let result = try await composio.connect("gmail")
        XCTAssertEqual(result, .connected)
        XCTAssertEqual(server.calls, [item("gmail", "list")])
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true)
    }

    // MARK: S2 search

    func testASearchResultThatIsNotOnTheFrontPageConnectsWithListThenAddForItsSlug() async throws {
        let catalog = ComposioCatalog.shared
        let hit = try XCTUnwrap(catalog.search("Basecamp").first { $0.slug == "basecamp" })
        XCTAssertFalse(hit.isPicked, "Basecamp is not on the front page")
        XCTAssertFalse(catalog.picked.contains { $0.slug == "basecamp" })
        let composio = signedIn()
        let result = try await composio.connect(hit.slug)
        XCTAssertEqual(result, .link(URL(string: "https://connect.composio.dev/link/lk_basecamp")!))
        XCTAssertEqual(server.calls, [item("basecamp", "list"), item("basecamp", "add")])
        XCTAssertEqual(composio.apps.last?.slug, "basecamp", "the row is added to the list")
        XCTAssertEqual(composio.apps.last?.name, "Basecamp")
    }

    func testSearchRanksNameMatchesFirstAndStopsAtFifty() {
        let catalog = ComposioCatalog.shared
        XCTAssertEqual(catalog.search("todoist").first?.slug, "todoist")
        XCTAssertEqual(catalog.search("GMAIL").first?.slug, "gmail", "case does not matter")
        XCTAssertEqual(catalog.search("microsoft teams").first?.slug, "microsoft_teams", "a space finds an underscore")
        XCTAssertEqual(catalog.search("a").count, ComposioCatalog.searchLimit)
        XCTAssertEqual(ComposioCatalog.searchLimit, 50)
        XCTAssertEqual(catalog.search("   ").count, 0)
        XCTAssertEqual(catalog.search("zzzzqqqq").count, 0)
        let ranks = catalog.search("git").prefix(5).map(\.slug)
        XCTAssertTrue(ranks.contains("github"), "a picked app beats other apps of the same rank: \(ranks)")
        XCTAssertTrue(catalog.search("basecamp").contains { $0.slug == "basecamp" })
    }

    // MARK: S3 marks

    func testEachSignInKindHasItsMark() throws {
        let catalog = ComposioCatalog.shared
        XCTAssertEqual(ComposioCatalog.SignIn.apiKey.mark, "Needs an API key")
        XCTAssertEqual(ComposioCatalog.SignIn.ownApp.mark, "Needs your own OAuth app")
        XCTAssertEqual(ComposioCatalog.SignIn.dcrOAuth.mark, "Sign-in may need extra steps")
        XCTAssertNil(ComposioCatalog.SignIn.browser.mark)
        XCTAssertNil(ComposioCatalog.SignIn.none.mark)
        for kind in [ComposioCatalog.SignIn.apiKey, .ownApp, .dcrOAuth, .browser, .none] {
            XCTAssertTrue(catalog.entries.contains { $0.signIn == kind }, "the catalogue has a \(kind) app")
        }
        XCTAssertEqual(catalog.entry("gmail")?.signIn, .browser)
        XCTAssertEqual(catalog.entry("trello")?.signIn, .browser, "OAUTH1 with a managed app")
        XCTAssertEqual(catalog.entry("_1password")?.signIn, .apiKey)
        let own = try XCTUnwrap(catalog.entries.first { $0.signIn == .ownApp })
        let model = ConnectAppsModel(signedIn: true, apps: [], query: own.name)
        XCTAssertEqual(model.results.first { $0.slug == own.slug }?.mark, "Needs your own OAuth app", "the mark shows before Connect")
    }

    // MARK: S4 signed out

    func testSignedOutTheScreenStillListsTheAppsAndConnectStartsTheFlow() {
        let model = ConnectAppsModel(signedIn: false, apps: [])
        XCTAssertEqual(model.sections.map(\.category), ComposioCatalog.shared.categories)
        XCTAssertEqual(model.sections.flatMap(\.tiles).count, 41)
        XCTAssertTrue(model.sections.flatMap(\.tiles).allSatisfy { $0.control == .connect && !$0.connected })
        XCTAssertTrue(model.sections.allSatisfy { $0.shown.count <= ConnectAppsModel.tilesPerSection })
        XCTAssertEqual(model.connectedCount, 0)
        XCTAssertTrue(ConnectAppsModel(signedIn: false, apps: [], query: "basecamp").results.allSatisfy { $0.control == .connect })
    }

    func testViewAllAndTheChipsShowEveryTileOfACategory() {
        var model = ConnectAppsModel(signedIn: true, apps: [])
        let docs = model.sections.first { $0.category == "Docs and files" }
        XCTAssertEqual(docs?.tiles.count, 10)
        XCTAssertEqual(docs?.shown.count, 6)
        XCTAssertEqual(docs?.hasMore, true)
        model.expanded = ["Docs and files"]
        XCTAssertEqual(model.sections.first { $0.category == "Docs and files" }?.hasMore, false)
        model.expanded = []
        model.category = "Docs and files"
        XCTAssertEqual(model.sections.map(\.category), ["Docs and files"])
        XCTAssertEqual(model.sections.first?.shown.count, 10)
        XCTAssertEqual(model.chips.count, ComposioCatalog.shared.categories.count + 1)
        XCTAssertNil(model.chips.first ?? "x")
    }

    // MARK: S5 disconnect

    func testDisconnectRemovesEachActiveAccountThenListsAgain() async throws {
        server.activate("gmail", "gmail_test1", "person@example.com")
        server.activate("gmail", "gmail_test2", "other@example.com")
        let composio = signedIn()
        await composio.refreshApps()
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.accounts.map(\.id), ["gmail_test1", "gmail_test2"])
        let before = server.calls.count
        try await composio.disconnect("gmail")
        XCTAssertEqual(Array(server.calls.dropFirst(before)), [item("gmail", "list"), item("gmail", "remove", id: "gmail_test1"),
                                                                item("gmail", "remove", id: "gmail_test2"), item("gmail", "list")])
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, false)
        XCTAssertTrue(composio.canDisconnectInApp, "a browser sign-in can remove too")
    }

    func testDisconnectWorksWithASignInCredentialAndAnAPIKeyAlike() async throws {
        server.activate("slack", "slack_test1", "person@example.com")
        let store = ComposioCredentialStore(store: InMemorySecretStore())
        store.save(ComposioCredential(kind: .signIn, secret: "token", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600)))
        let composio = ComposioAPI(store: store, transport: server.transport())
        try await composio.disconnect("slack")
        XCTAssertTrue(server.calls.contains(item("slack", "remove", id: "slack_test1")))
        XCTAssertEqual(composio.apps.first { $0.slug == "slack" }?.connected, false)
    }

    func testAFailedRemoveThrowsAndTheAppStaysConnected() async throws {
        server.activate("gmail", "gmail_test1", "person@example.com")
        server.failRemoves()
        let composio = signedIn()
        do { try await composio.disconnect("gmail"); XCTFail("should throw") } catch {
            XCTAssertEqual(error.localizedDescription, "remove failed", "the screen opens Composio's manage page for this error")
        }
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true)
    }

    func testARemoveAnswerThatSaysErrorFailsEvenWhenNotMarkedAsAnError() async throws {
        server.activate("gmail", "gmail_test1", "person@example.com")
        server.failRemoves(#"{"successful":false,"error":"cannot remove"}"#)
        let composio = signedIn()
        do { try await composio.disconnect("gmail"); XCTFail("should throw") } catch {
            XCTAssertEqual(error.localizedDescription, "cannot remove")
        }
    }

    func testAnyRemoveAnswerWithoutAnErrorCountsAndTheFollowingListDecides() async throws {
        server.activate("gmail", "gmail_test1", "person@example.com")
        server.failRemoves(#"{"data":{"message":"done"}}"#)
        let composio = signedIn()
        do { try await composio.disconnect("gmail"); XCTFail("the list still shows an account") } catch {
            XCTAssertEqual(error.localizedDescription, "Composio still shows Gmail as connected.")
        }
        XCTAssertNil(ComposioMCPClient.failure(in: #"{"data":{"message":"done"}}"#))
        XCTAssertNil(ComposioMCPClient.failure(in: "removed"))
        XCTAssertEqual(ComposioMCPClient.failure(in: #"{"error":{"message":"nope"}}"#), "nope")
    }

    // MARK: S7 apps connected through chat

    func testAnAppConnectedInChatIsKnownAndListedAtTheNextRefresh() async throws {
        let known = ComposioKnownApps()
        let composio = signedIn(known: known)
        await composio.loadCredential()
        func ask(_ toolkits: [Any]) async throws {
            let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                          "params": ["name": "COMPOSIO_MANAGE_CONNECTIONS", "arguments": ["toolkits": toolkits]]]
            _ = await MCPEndpoint.handle(try JSONSerialization.data(withJSONObject: message), automations: nil, tasks: nil, composio: composio)
        }
        try await ask(["basecamp"])
        try await ask([["name": "Asana2", "action": "list"], ["name": "not a slug!"], ["name": "../x"]])
        XCTAssertEqual(known.slugs, ["basecamp", "asana2"], "strings and {name} objects both count, and a name that is not a slug is dropped")
        server.activate("basecamp", "basecamp_test1", "person@example.com")
        await composio.refreshApps()
        XCTAssertEqual(composio.apps.count, 41 + 2)
        let model = ConnectAppsModel(signedIn: true, apps: composio.apps)
        XCTAssertEqual(model.connectedRows.map(\.slug), ["basecamp"], "connected through chat, so it counts")
        XCTAssertEqual(model.connectedRows.first?.name, "Basecamp")
        XCTAssertEqual(known.slugs.last, "basecamp")
    }

    func testTheKnownAppsFileKeepsOneHundredSlugsAndGoesOnSignOut() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-known-\(UUID().uuidString)/composio-apps.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = ComposioKnownApps(file: file)
        store.add((0..<130).map { "app\($0)" })
        XCTAssertEqual(store.slugs.count, 100)
        XCTAssertEqual(store.slugs.first, "app30", "the oldest drop first")
        XCTAssertEqual(ComposioKnownApps(file: file).slugs, store.slugs, "a new instance reads the file")
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(text.contains("@"), "slugs only")
        let composio = ComposioAPI(store: ComposioCredentialStore(store: InMemorySecretStore()), transport: server.transport(), known: store)
        composio.signOut()
        XCTAssertEqual(store.slugs, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(ComposioKnownApps.fileName, "composio-apps.json")
    }

    // MARK: S9 connected list

    func testTheConnectedCountAndListShowEachAccountLabel() async throws {
        server.activate("gmail", "gmail_test1", "person@example.com")
        server.activate("gmail", "gmail_test2", "other@example.com")
        server.activate("slack", "slack_test1", "person@example.com")
        let composio = signedIn()
        await composio.refreshApps()
        let model = ConnectAppsModel(signedIn: true, apps: composio.apps)
        XCTAssertEqual(model.connectedCount, 2)
        XCTAssertEqual(model.connectedTitle, "2 connected")
        XCTAssertEqual(model.connectedRows.map(\.name), ["Gmail", "Slack"])
        XCTAssertEqual(model.connectedRows.first?.accounts, ["person@example.com", "other@example.com"])
        XCTAssertEqual(ConnectAppsModel(signedIn: false, apps: composio.apps).connectedCount, 0, "a signed-out Composio has no apps of its own")
    }

    // MARK: List answer shapes

    /// A recorded answer for a connected app, with made-up values.
    static let connectedAnswer = #"{"data":{"results":{"gmail":{"toolkit":"gmail","status":"active","accounts":[{"id":"gmail_test1","status":"active","is_default":true,"user_info":{"email":"person@example.com"},"account_type":"PRIVATE"},{"id":"gmail_test2","status":"active","is_default":false,"user_info":{"email":"other@example.com"},"account_type":"PRIVATE"}]}}}}"#

    func testTheNewListShapeGivesTheAccountsAndTheirEmails() throws {
        let found = try ComposioMCPClient.connections(in: Self.connectedAnswer, requested: [("gmail", "Gmail")])
        let gmail = try XCTUnwrap(found.apps.first)
        XCTAssertTrue(gmail.connected)
        XCTAssertEqual(gmail.account, "person@example.com")
        XCTAssertEqual(gmail.accounts, [.init(id: "gmail_test1", label: "person@example.com"), .init(id: "gmail_test2", label: "other@example.com")])
    }

    func testInitiatedWithNoAccountsIsNotConnectedWhateverElseTheEntryHas() throws {
        for text in [#"{"toolkit":"gmail","status":"initiated","accounts":[]}"#, #"{"toolkit":"gmail","status":"active","accounts":[]}"#,
                     #"{"data":{"results":{"gmail":{"toolkit":"gmail","status":"initiated","accounts":[]}}}}"#,
                     #"{"data":{"results":[{"toolkit":"gmail","status":"initiated","accounts":[]}]}}"#] {
            let found = try ComposioMCPClient.connections(in: text, requested: [("gmail", "Gmail")])
            XCTAssertEqual(found.apps.first?.connected, false, text)
            XCTAssertEqual(found.apps.first?.accounts, [], text)
        }
    }

    func testAnAnswerThatIsTheEntryItselfIsRead() throws {
        let found = try ComposioMCPClient.connections(in: #"{"toolkit":"gmail","status":"active","accounts":[{"id":"gmail_test1","status":"active","user_info":{"email":"person@example.com"}}]}"#,
                                                      requested: [("gmail", "Gmail")])
        XCTAssertEqual(found.apps.first?.connected, true)
        XCTAssertEqual(found.apps.first?.account, "person@example.com")
    }

    func testTheDefaultListForTheIPhoneStaysTheTwelveApps() async throws {
        let store = ComposioCredentialStore(store: InMemorySecretStore())
        store.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        let account = ComposioAccount(store: store, transport: server.transport())
        await account.refreshApps()
        XCTAssertEqual(account.apps.map(\.slug), ComposioMCPClient.catalog.map(\.slug))
        XCTAssertEqual(ComposioMCPClient.catalog.count, 12)
    }

    // MARK: S6 and S8 catalogue

    func testTheCatalogueIsCompiledInAndHasNoNeedForTheNetwork() {
        XCTAssertEqual(ComposioCatalog.shared.entries.count, 2580)
        XCTAssertEqual(ComposioCatalog.shared.picked.count, 41)
        XCTAssertEqual(ComposioCatalog.shared.categories.count, 8)
        XCTAssertNil(ComposioCatalog.shared.entry("no-such-app"))
        XCTAssertEqual(ComposioCatalog.shared.name(of: "no-such-app"), "no-such-app")
    }

    private func repoFile(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path)
    }

    func testTheCatalogueFileAndTheSwiftDataAgreeAndEveryPickedAndOnboardingSlugExists() throws {
        let file = try Data(contentsOf: repoFile("Resources/composio/catalog.json"))
        let fromFile = ComposioCatalog(json: String(decoding: file, as: UTF8.self))
        XCTAssertEqual(fromFile.entries, ComposioCatalog.shared.entries, "run scripts/gen_composio_catalog.py")
        let picked = try JSONSerialization.jsonObject(with: Data(contentsOf: repoFile("Resources/composio/picked.json"))) as? [[String: Any]] ?? []
        let pickedSlugs = picked.compactMap { $0["slug"] as? String }
        XCTAssertEqual(pickedSlugs, ComposioCatalog.shared.picked.map(\.slug), "same apps in the same order")
        XCTAssertEqual(Set(pickedSlugs).count, pickedSlugs.count)
        for entry in ComposioCatalog.shared.picked {
            XCTAssertFalse(entry.description?.isEmpty ?? true, entry.slug)
            XCTAssertNotNil(entry.category, entry.slug)
        }
        for tile in OnboardingApps.tiles {
            XCTAssertTrue(pickedSlugs.contains(tile.slug), "the onboarding app \(tile.slug) is in the picked list")
            XCTAssertNotNil(ComposioCatalog.shared.entry(tile.slug), tile.slug)
        }
        for app in ComposioMCPClient.catalog { XCTAssertNotNil(ComposioCatalog.shared.entry(app.slug), app.slug) }
    }

    func testEveryPickedAppHasABundledIcon() {
        for entry in ComposioCatalog.shared.picked {
            let found = ["svg", "png"].contains { FileManager.default.fileExists(atPath: repoFile("Resources/app-icons/\(entry.slug).\($0)").path) }
            XCTAssertTrue(found, "Resources/app-icons/\(entry.slug)")
        }
    }
}
