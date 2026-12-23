import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import IronPetCore

/// S56, S59: the models.dev price file, the cost it gives and the once a day list. The file is a small synthetic stand-in with the same
/// shape as https://models.dev/api.json, not a copy of the real one.
final class DesktopPriceTests: XCTestCase {
    private func file(_ anthropic: [String: Any] = [:], openai: [String: Any] = [:], other: [String: Any] = [:]) -> Data {
        let root: [String: Any] = ["anthropic": ["models": anthropic], "openai": ["models": openai], "mistral": ["models": other]]
        return try! JSONSerialization.data(withJSONObject: root)
    }

    private func model(_ input: Any, _ output: Any, read: Double? = nil, write: Double? = nil, tiers: [[String: Any]]? = nil) -> [String: Any] {
        var cost: [String: Any] = ["input": input, "output": output]
        if let read { cost["cache_read"] = read }
        if let write { cost["cache_write"] = write }
        if let tiers { cost["tiers"] = tiers }
        return ["cost": cost]
    }

    // MARK: Saved date

    func testTheSavedDateIsReportedOnlyForAModelWithASavedPrice() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prices-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("desktop-prices.json")
        let list = DesktopPriceList(file: url, fetcher: NeverFetcher())
        XCTAssertNil(list.savedDate(provider: "anthropic", model: "claude-x"))
        let saved = #"{"checkedAt": 1, "date": "2026-12-19", "prices": {"anthropic/claude-x": {"base": {"input": 2, "output": 10}, "tiers": []}}}"#
        try Data(saved.utf8).write(to: url)
        let fresh = DesktopPriceList(file: url, fetcher: NeverFetcher())
        XCTAssertEqual(fresh.savedDate(provider: "anthropic", model: "claude-x"), "2026-12-19")
        XCTAssertEqual(fresh.savedDate(provider: "anthropic", model: "claude-x-20260101"), "2026-12-19")
        XCTAssertNil(fresh.savedDate(provider: "anthropic", model: "claude-y"))
    }

    // MARK: Parser

    func testANormalModelIsParsedPerMillionTokens() throws {
        let parsed = try XCTUnwrap(DesktopPriceParser.parse(file(["claude-x": model(3.0, 15.0, read: 0.3, write: 3.75)]), keeping: [:]))
        let price = try XCTUnwrap(parsed["anthropic/claude-x"])
        XCTAssertEqual(price.base, .init(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75))
        XCTAssertEqual(price.tiers, [])
    }

    func testOnlyTheDesktopAgentsProvidersAreKept() throws {
        let parsed = try XCTUnwrap(DesktopPriceParser.parse(file(["a": model(1, 2)], openai: ["b": model(1, 2)], other: ["c": model(1, 2)]), keeping: [:]))
        XCTAssertEqual(Set(parsed.keys), ["anthropic/a", "openai/b"])
    }

    func testATierAbove100000PromptTokensReplacesTheBasePrice() throws {
        let tier: [String: Any] = ["tier": ["type": "context", "size": 100_000], "input": 6.0, "output": 22.5]
        let parsed = try XCTUnwrap(DesktopPriceParser.parse(file(["claude-x": model(3.0, 15.0, tiers: [tier])]), keeping: [:]))
        let price = try XCTUnwrap(parsed["anthropic/claude-x"])
        XCTAssertEqual(price.tiers.map(\.size), [100_000])
        let small = DesktopUsage(input: 50_000, output: 1_000_000)
        XCTAssertEqual(price.cost(small), 0.05 * 3 + 15, accuracy: 1e-9)
        let long = DesktopUsage(input: 200_000, output: 1_000_000)
        XCTAssertEqual(price.cost(long), 0.2 * 6 + 22.5, accuracy: 1e-9)
        let edge = DesktopUsage(input: 100_000, output: 0)
        XCTAssertEqual(price.cost(edge), 0.1 * 3, accuracy: 1e-9, "the tier starts above its size, not at it")
    }

    func testBrokenNegativeAndNonNumericPricesAreLeftOut() throws {
        let broken: [String: Any] = ["cost": ["input": 3.0]]
        let parsed = try XCTUnwrap(DesktopPriceParser.parse(file([
            "negative": model(-1.0, 2.0), "text": model("3", 15.0), "missing-cost": [:], "no-output": broken,
            "bad-tier": model(3.0, 15.0, tiers: [["tier": ["size": 0], "input": 1.0, "output": 1.0]]),
            "good": model(1.0, 2.0),
        ]), keeping: [:]))
        XCTAssertEqual(Set(parsed.keys), ["anthropic/good"])
    }

    func testAModelWithoutACachePriceIsStillParsed() throws {
        let parsed = try XCTUnwrap(DesktopPriceParser.parse(file(["m": model(1.0, 2.0)]), keeping: [:]))
        XCTAssertNil(parsed["anthropic/m"]?.base.cacheRead)
    }

    func testATenfoldJumpKeepsTheSavedPrice() throws {
        let old = ["anthropic/m": DesktopPrice(base: .init(input: 3, output: 15))]
        let jumped = try XCTUnwrap(DesktopPriceParser.parse(file(["m": model(30.1, 15.0)]), keeping: old))
        XCTAssertEqual(jumped["anthropic/m"]?.base.input, 3)
        let drop = try XCTUnwrap(DesktopPriceParser.parse(file(["m": model(3.0, 1.0)]), keeping: old))
        XCTAssertEqual(drop["anthropic/m"]?.base.output, 15, "a tenfold drop is refused too")
        let fine = try XCTUnwrap(DesktopPriceParser.parse(file(["m": model(5.0, 25.0)]), keeping: old))
        XCTAssertEqual(fine["anthropic/m"]?.base.input, 5)
    }

    func testASavedModelThatDisappearsFromTheFileKeepsItsPrice() throws {
        let old = ["anthropic/gone": DesktopPrice(base: .init(input: 3, output: 15))]
        let parsed = try XCTUnwrap(DesktopPriceParser.parse(file(["new": model(1, 2)]), keeping: old))
        XCTAssertNotNil(parsed["anthropic/gone"])
        XCTAssertNotNil(parsed["anthropic/new"])
    }

    func testAFileThatIsNotJSONGivesNil() {
        XCTAssertNil(DesktopPriceParser.parse(Data("<html>".utf8), keeping: [:]))
        XCTAssertNil(DesktopPriceParser.parse(Data("[1,2]".utf8), keeping: [:]))
    }

    // MARK: Cost

    func testAMissingCachePriceFallsBackToTheInputPrice() {
        let price = DesktopPrice(base: .init(input: 2, output: 10))
        let usage = DesktopUsage(input: 1_000_000, output: 0, cacheRead: 1_000_000, cacheWrite: 1_000_000)
        XCTAssertEqual(price.cost(usage), 6, accuracy: 1e-9)
    }

    func testAnUnreportedCountCostsNothing() {
        let price = DesktopPrice(base: .init(input: 2, output: 10))
        XCTAssertEqual(price.cost(DesktopUsage(input: nil, output: 1_000_000)), 10, accuracy: 1e-9)
        XCTAssertEqual(price.cost(DesktopUsage()), 0)
    }

    func testUsageTotalsAndEmptiness() {
        XCTAssertTrue(DesktopUsage().isEmpty)
        XCTAssertFalse(DesktopUsage(output: 0).isEmpty, "a reported zero is not an unreported count")
        let usage = DesktopUsage(input: 1, output: 2, cacheRead: 3, cacheWrite: 4)
        XCTAssertEqual(usage.total, 10)
        XCTAssertEqual(usage.prompt, 8)
    }

    // MARK: Price list

    private final class FakeFetcher: DesktopPriceFetching, @unchecked Sendable {
        var calls: [(url: URL, etag: String?)] = []
        var result: Result<DesktopPriceResponse, Error>
        init(_ result: Result<DesktopPriceResponse, Error>) { self.result = result }
        func fetch(_ url: URL, etag: String?) async throws -> DesktopPriceResponse {
            calls.append((url, etag))
            return try result.get()
        }
    }

    private final class Clock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
    }

    private func makeList(_ fetcher: FakeFetcher, clock: Clock, directory: URL) -> DesktopPriceList {
        DesktopPriceList(file: directory.appendingPathComponent("prices.json"), fetcher: fetcher, now: { clock.date })
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("price-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testTheListIsFetchedOncePerDayAndTheUrlHasNoQuery() async throws {
        let directory = try temporaryDirectory()
        let fetcher = FakeFetcher(.success(.init(status: 200, data: file(["claude-x": model(3.0, 15.0)]), etag: "\"v1\"")))
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let list = makeList(fetcher, clock: clock, directory: directory)
        let first = await list.price(provider: "anthropic", model: "claude-x")
        XCTAssertEqual(first?.price.base.input, 3)
        XCTAssertEqual(first?.date, DesktopPriceList.day(clock.date))
        _ = await list.price(provider: "anthropic", model: "claude-x")
        XCTAssertEqual(fetcher.calls.count, 1, "the second request in the same day does not fetch")
        XCTAssertNil(fetcher.calls[0].etag)
        XCTAssertNil(fetcher.calls[0].url.query)
        XCTAssertEqual(fetcher.calls[0].url, DesktopPriceList.url)
        clock.date.addTimeInterval(DesktopPriceList.interval + 1)
        _ = await list.price(provider: "anthropic", model: "claude-x")
        XCTAssertEqual(fetcher.calls.count, 2)
        XCTAssertEqual(fetcher.calls[1].etag, "\"v1\"", "If-None-Match carries the saved tag")
    }

    func testAnUnchangedAnswerKeepsTheSavedPrices() async throws {
        let directory = try temporaryDirectory()
        let fetcher = FakeFetcher(.success(.init(status: 200, data: file(["claude-x": model(3.0, 15.0)]), etag: "\"v1\"")))
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let list = makeList(fetcher, clock: clock, directory: directory)
        _ = await list.price(provider: "anthropic", model: "claude-x")
        fetcher.result = .success(.init(status: 304, data: Data(), etag: nil))
        clock.date.addTimeInterval(DesktopPriceList.interval + 1)
        let again = await list.price(provider: "anthropic", model: "claude-x")
        XCTAssertEqual(again?.price.base.input, 3)
    }

    func testOfflineUsesTheCopyOnDiskAndAsksOnlyOncePerDay() async throws {
        let directory = try temporaryDirectory()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let online = FakeFetcher(.success(.init(status: 200, data: file(["claude-x": model(3.0, 15.0)]), etag: nil)))
        _ = await makeList(online, clock: clock, directory: directory).price(provider: "anthropic", model: "claude-x")
        // A new list object, as after a relaunch, with no network a day later.
        clock.date.addTimeInterval(DesktopPriceList.interval + 1)
        let offline = FakeFetcher(.failure(URLError(.notConnectedToInternet)))
        let list = makeList(offline, clock: clock, directory: directory)
        let saved = await list.price(provider: "anthropic", model: "claude-x")
        XCTAssertEqual(saved?.price.base.output, 15)
        _ = await list.price(provider: "anthropic", model: "claude-x")
        XCTAssertEqual(offline.calls.count, 1, "a failed attempt counts, so an offline Mac asks once a day")
    }

    func testAModelWithNoPriceGivesNil() async throws {
        let directory = try temporaryDirectory()
        let fetcher = FakeFetcher(.success(.init(status: 200, data: file(["claude-x": model(3.0, 15.0)]), etag: nil)))
        let list = makeList(fetcher, clock: Clock(Date(timeIntervalSince1970: 1_800_000_000)), directory: directory)
        let unknown = await list.price(provider: "anthropic", model: "mystery")
        XCTAssertNil(unknown)
    }

    func testNoPricesAtAllWhenTheFirstFetchFails() async throws {
        let directory = try temporaryDirectory()
        let fetcher = FakeFetcher(.failure(URLError(.timedOut)))
        let list = makeList(fetcher, clock: Clock(Date(timeIntervalSince1970: 1_800_000_000)), directory: directory)
        let none = await list.price(provider: "anthropic", model: "claude-x")
        XCTAssertNil(none)
    }

    func testADatedModelIdFallsBackToTheUndatedPrice() async throws {
        let directory = try temporaryDirectory()
        let fetcher = FakeFetcher(.success(.init(status: 200, data: file(["claude-x": model(3.0, 15.0)]), etag: nil)))
        let list = makeList(fetcher, clock: Clock(Date(timeIntervalSince1970: 1_800_000_000)), directory: directory)
        let dated = await list.price(provider: "anthropic", model: "claude-x-20260101")
        XCTAssertEqual(dated?.price.base.input, 3)
    }

    func testAStoredCostDoesNotChangeWhenThePriceDoes() {
        // The price applies when the event is recorded. What is stored is a number and the day, so a later price cannot reach it.
        let usage = DesktopUsage(input: 1_000_000, output: 1_000_000)
        let before = DesktopPrice(base: .init(input: 3, output: 15)).cost(usage)
        let after = DesktopPrice(base: .init(input: 4, output: 20)).cost(usage)
        XCTAssertEqual(before, 18)
        XCTAssertNotEqual(before, after)
    }

    func testTheDayIsInUTC() {
        XCTAssertEqual(DesktopPriceList.day(Date(timeIntervalSince1970: 0)), "1970-01-01")
        XCTAssertEqual(DesktopPriceList.day(Date(timeIntervalSince1970: 86_399)), "1970-01-01")
        XCTAssertEqual(DesktopPriceList.day(Date(timeIntervalSince1970: 86_400)), "1970-01-02")
    }
}


private struct NeverFetcher: DesktopPriceFetching {
    func fetch(_ url: URL, etag: String?) async throws -> DesktopPriceResponse { throw URLError(.notConnectedToInternet) }
}
