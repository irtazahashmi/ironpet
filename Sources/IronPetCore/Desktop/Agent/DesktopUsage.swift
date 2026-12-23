import Foundation
import IronPetKit

/// What a provider reported for one model request. A nil count was not reported, which differs from zero.
package struct DesktopUsage: Equatable, Sendable {
    package var input: Int?
    package var output: Int?
    package var cacheRead: Int?
    package var cacheWrite: Int?

    package init(input: Int? = nil, output: Int? = nil, cacheRead: Int? = nil, cacheWrite: Int? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    package var isEmpty: Bool { input == nil && output == nil && cacheRead == nil && cacheWrite == nil }
    package var total: Int { (input ?? 0) + (output ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0) }
    /// Every token of the prompt, which is what a price tier's size is compared with.
    package var prompt: Int { (input ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0) }
}

/// A model's price in USD per million tokens. A tier replaces the base price when the prompt is longer than its size.
package struct DesktopPrice: Equatable, Codable, Sendable {
    package struct Rates: Equatable, Codable, Sendable {
        package var input: Double
        package var output: Double
        package var cacheRead: Double?
        package var cacheWrite: Double?

        package init(input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheWrite = cacheWrite
        }
    }

    package struct Tier: Equatable, Codable, Sendable {
        package var size: Int
        package var rates: Rates
        package init(size: Int, rates: Rates) {
            self.size = size
            self.rates = rates
        }
    }

    package var base: Rates
    package var tiers: [Tier]

    package init(base: Rates, tiers: [Tier] = []) {
        self.base = base
        self.tiers = tiers
    }

    /// USD for the usage. A missing cache price falls back to the input price, so cached tokens are never counted as free.
    package func cost(_ usage: DesktopUsage) -> Double {
        let rates = tiers.filter { usage.prompt > $0.size }.max { $0.size < $1.size }?.rates ?? base
        let parts: [(Int?, Double)] = [(usage.input, rates.input), (usage.output, rates.output),
                                       (usage.cacheRead, rates.cacheRead ?? rates.input), (usage.cacheWrite, rates.cacheWrite ?? rates.input)]
        return parts.reduce(0) { $0 + Double($1.0 ?? 0) * $1.1 / 1_000_000 }
    }
}

/// The saved price list: only the providers the desktop agent uses, as of `date`.
package struct DesktopPriceTable: Equatable, Codable, Sendable {
    package var etag: String?
    /// When the list was last asked for, whatever the answer was. At most one fetch a day follows from this.
    package var checkedAt: Date?
    /// The day the prices were read, "yyyy-MM-dd", stored with each cost.
    package var date: String?
    /// "provider/model" to price.
    package var prices: [String: DesktopPrice] = [:]

    package init(etag: String? = nil, checkedAt: Date? = nil, date: String? = nil, prices: [String: DesktopPrice] = [:]) {
        self.etag = etag
        self.checkedAt = checkedAt
        self.date = date
        self.prices = prices
    }
}

package enum DesktopPriceParser {
    package static let providers = ["anthropic", "openai"]
    /// A new price more than this many times above or below the saved one is refused as broken.
    package static let maxJump = 10.0

    /// The prices of `providers` in a models.dev file. A model with a negative, missing or non-numeric price is left out of the result,
    /// and one whose price jumped by more than `maxJump` against `old` keeps the old price.
    package static func parse(_ data: Data, keeping old: [String: DesktopPrice]) -> [String: DesktopPrice]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var result = old
        for provider in providers {
            guard let models = (root[provider] as? [String: Any])?["models"] as? [String: Any] else { continue }
            for (id, value) in models {
                guard let cost = (value as? [String: Any])?["cost"] as? [String: Any], let base = rates(cost) else { continue }
                var tiers: [DesktopPrice.Tier] = []
                var valid = true
                for tier in cost["tiers"] as? [[String: Any]] ?? [] {
                    guard let size = (tier["tier"] as? [String: Any])?["size"] as? Int, size > 0, let rates = rates(tier) else { valid = false; break }
                    tiers.append(.init(size: size, rates: rates))
                }
                guard valid else { continue }
                let price = DesktopPrice(base: base, tiers: tiers)
                let key = "\(provider)/\(id)"
                if let previous = old[key], jumped(previous, price) { continue }
                result[key] = price
            }
        }
        return result
    }

    private static func rates(_ cost: [String: Any]) -> DesktopPrice.Rates? {
        func number(_ key: String) -> Double?? {
            guard let raw = cost[key] else { return .some(nil) }
            guard let value = (raw as? NSNumber)?.doubleValue, value.isFinite, value >= 0 else { return nil }
            return .some(value)
        }
        guard let input = number("input"), let output = number("output"), let read = number("cache_read"), let write = number("cache_write"),
              let input, let output else { return nil }
        return .init(input: input, output: output, cacheRead: read, cacheWrite: write)
    }

    private static func jumped(_ old: DesktopPrice, _ new: DesktopPrice) -> Bool {
        func off(_ a: Double, _ b: Double) -> Bool {
            if a == 0 || b == 0 { return a != b && max(a, b) > 1 }
            return max(a, b) / min(a, b) > maxJump
        }
        return off(old.base.input, new.base.input) || off(old.base.output, new.base.output)
    }
}

package struct DesktopPriceResponse: Sendable {
    package var status: Int
    package var data: Data
    package var etag: String?
    package init(status: Int, data: Data, etag: String?) {
        self.status = status
        self.data = data
        self.etag = etag
    }
}

package protocol DesktopPriceFetching: Sendable {
    /// A plain GET of `url` with `If-None-Match` when `etag` is set. No other header, no query and no identifier.
    func fetch(_ url: URL, etag: String?) async throws -> DesktopPriceResponse
}

/// The prices the estimated cost uses, from a public file fetched at most once a day and kept in `ironpet.db` (or a file in tests) for offline use.
package final class DesktopPriceList: @unchecked Sendable { // `table` is touched only under `lock`.
    package static let url = URL(string: "https://models.dev/api.json")!
    package static let interval: TimeInterval = 86_400

    package static let migrations: [Database.Migration] = [
        .init(654, "usage: cached model price table for desktop helper", sql: """
            CREATE TABLE IF NOT EXISTS desktop_price_cache (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                payload_json TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            """),
    ]

    private let file: URL?
    private let database: Database?
    private let fetcher: DesktopPriceFetching
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var table: DesktopPriceTable?
    private var fetching = false

    package init(file: URL, fetcher: DesktopPriceFetching, now: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file
        self.database = nil
        self.fetcher = fetcher
        self.now = now
    }

    package init(database: Database, fetcher: DesktopPriceFetching, now: @escaping @Sendable () -> Date = { Date() }) {
        self.file = nil
        self.database = database
        self.fetcher = fetcher
        self.now = now
    }

    /// Reads the cached table from `database`, for migration verification.
    package static func loadTable(from database: Database) -> DesktopPriceTable? {
        try? database.read { db in
            let rows = try db.rows("SELECT payload_json FROM desktop_price_cache WHERE id = 1")
            guard let json = rows.first?.first as? String else { return nil }
            return try JSONDecoder().decode(DesktopPriceTable.self, from: Data(json.utf8))
        }
    }

    /// Writes `table` into `database`, for one-time migration from `desktop-prices.json`.
    package static func saveTable(_ table: DesktopPriceTable, to database: Database, now: Date = Date()) throws {
        let data = try JSONEncoder().encode(table)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        try database.write { db in
            try db.execute(
                "INSERT INTO desktop_price_cache (id, payload_json, updated_at) VALUES (1, ?, ?) " +
                "ON CONFLICT(id) DO UPDATE SET payload_json = excluded.payload_json, updated_at = excluded.updated_at",
                [json, now.timeIntervalSince1970]
            )
        }
    }

    /// The saved price of `model` and the day it is from. Fetches the list first when it was last asked for more than a day ago.
    package func price(provider: String, model: String) async -> (price: DesktopPrice, date: String)? {
        await refreshIfDue()
        let table = current()
        guard let date = table.date else { return nil }
        for key in Self.keys(provider, model) {
            if let price = table.prices[key] { return (price, date) }
        }
        return nil
    }

    /// The saved price of `model`, read from the file as it is. It never fetches, so it is cheap enough to call between two model turns.
    package func savedPrice(provider: String, model: String) -> DesktopPrice? {
        let table = current()
        guard table.date != nil else { return nil }
        for key in Self.keys(provider, model) { if let price = table.prices[key] { return price } }
        return nil
    }

    /// The day of the saved list when it holds a price for `model`, else nil. Never fetches.
    package func savedDate(provider: String, model: String) -> String? {
        let table = current()
        guard let date = table.date else { return nil }
        return Self.keys(provider, model).contains { table.prices[$0] != nil } ? date : nil
    }

    private static func keys(_ provider: String, _ model: String) -> [String] {
        var keys = ["\(provider)/\(model)"]
        // A dated id ("claude-x-20260101") falls back to the undated one.
        if let range = model.range(of: #"-\d{8}$"#, options: .regularExpression) { keys.append("\(provider)/\(model[..<range.lowerBound])") }
        return keys
    }

    private func current() -> DesktopPriceTable {
        lock.withLock {
            if let table { return table }
            let loaded: DesktopPriceTable
            if let database {
                loaded = Self.loadTable(from: database) ?? DesktopPriceTable()
            } else if let file {
                loaded = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(DesktopPriceTable.self, from: $0) } ?? DesktopPriceTable()
            } else {
                loaded = DesktopPriceTable()
            }
            table = loaded
            return loaded
        }
    }

    private func save(_ new: DesktopPriceTable) {
        lock.withLock { table = new }
        if let database {
            try? Self.saveTable(new, to: database, now: now())
        } else if let file {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(new) { try? data.write(to: file, options: .atomic) }
        }
    }

    private func refreshIfDue() async {
        var saved = current()
        let start = now()
        let due: Bool = lock.withLock {
            if fetching { return false }
            if let checked = saved.checkedAt, start.timeIntervalSince(checked) < Self.interval { return false }
            fetching = true
            return true
        }
        guard due else { return }
        defer { lock.withLock { fetching = false } }
        // The attempt counts even when it fails, so an offline Mac asks once a day, not once a request.
        saved.checkedAt = start
        do {
            let response = try await fetcher.fetch(Self.url, etag: saved.etag)
            if response.status == 200 {
                let old = saved.prices
                // Parsing 7 MB runs off the calling task's executor.
                let parsed = await Task.detached(priority: .utility) { DesktopPriceParser.parse(response.data, keeping: old) }.value
                if let parsed {
                    saved.prices = parsed
                    saved.etag = response.etag
                    saved.date = Self.day(start)
                }
            }
        } catch {}
        save(saved)
    }

    package static func day(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC") ?? .current, from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// Turns what a desktop agent request used into one usage event. It stores token counts, the model name and an estimated cost, and
/// nothing the user said or the screen showed.
package final class DesktopUsageReporter: @unchecked Sendable { // every stored property is a `let`.
    /// The app's reporter. Nil in tests and previews, which then record nothing.
    package nonisolated(unsafe) static var live: DesktopUsageReporter? // set once at launch, before any request can read it.

    private let store: @Sendable () -> UsageStore?
    private let prices: DesktopPriceList?

    package init(store: @escaping @Sendable () -> UsageStore?, prices: DesktopPriceList?) {
        self.store = store
        self.prices = prices
    }

    /// The cost of `usage` in USD from the saved price list, or nil when the usage is empty or the model has no saved price. Reads the
    /// file only: the 7 MB list is never downloaded here.
    /// The day of the saved price of `model`, or nil when there is none (the bench reads it to know the money limit will apply).
    package func savedPriceDate(provider: String, model: String) -> String? { prices?.savedDate(provider: provider, model: model) }

    package func cost(provider: String, model: String, usage: DesktopUsage) -> Double? {
        guard !usage.isEmpty, let price = prices?.savedPrice(provider: provider, model: model) else { return nil }
        return price.cost(usage)
    }

    /// Records one request, including a dropped, stopped or failed one, as long as the provider reported tokens.
    /// With `always`, a request whose provider reports no tokens at all (the ChatGPT plan through Codex) is still recorded, with its model
    /// and duration and no numbers, so the request count and time are complete. Nothing is estimated for it.
    package func report(provider: String, model: String, duration: TimeInterval, usage: DesktopUsage, always: Bool = false, at: Date = Date()) {
        guard !usage.isEmpty || always else { return }
        Task {
            var event = UsageEvent(at: at, feature: .desktopAgent, model: model, duration: duration, inputTokens: usage.input,
                                   outputTokens: usage.output, cacheReadTokens: usage.cacheRead, cacheWriteTokens: usage.cacheWrite,
                                   totalTokens: usage.isEmpty ? nil : usage.total)
            if !usage.isEmpty, let found = await prices?.price(provider: provider, model: model) {
                event.cost = found.price.cost(usage)
                event.currency = "USD"
                event.priceDate = found.date
            }
            store()?.record(event)
        }
    }
}
