import Foundation

/// The id an item gets when it is reopened. An inbox item's delete is final in sync, so a reopened item is a new record. Two devices
/// that reopen the same item while apart derive the same id, and sync merges their records into one.
public enum InboxReopen {
    /// 64-bit FNV-1a over the UTF-8 bytes. It has no platform dependency, so every target derives the same value.
    public static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return hash
    }

    private static func hex12(_ text: String) -> String {
        let digits = String(fnv1a(text) & 0xFFFF_FFFF_FFFF, radix: 16)
        return String(repeating: "0", count: 12 - digits.count) + digits
    }

    /// `inbox_` and 12 lowercase hex digits of the FNV-1a hash of `old + "/reopen"` (its low 48 bits).
    public static func id(after old: String) -> String { "inbox_" + hex12(old + "/reopen") }

    /// The entry id a copied source or note gets on the reopened item `newID`, from the entry it had on the old item.
    public static func entry(_ oldEntry: String, on newID: String) -> String { "reopen:\(newID)/" + hex12(oldEntry + "/" + newID) }

    /// The text of the failure when nothing remembers the item.
    public static let unavailable = "This task can't be reopened any more."
}

/// The due date as a row says it.
public struct InboxDueText: Equatable {
    /// Nil when the item has no due date to show.
    public var text: String?
    public var overdue: Bool

    public init(text: String?, overdue: Bool = false) { self.text = text; self.overdue = overdue }

    /// No due or a blank one has no text. A text that is not `yyyy-MM-dd` ("Friday") is shown as written and is not overdue. Before
    /// today: "Yesterday", else the day and short month (and the year when it is another year), overdue. Then "Today", "Tomorrow", the
    /// short weekday up to the end of the calendar week, and later the day and short month (with the year when it is another year).
    public static func make(_ due: String?, now: Date, calendar: Calendar, locale: Locale = .current) -> InboxDueText {
        guard let raw = due?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return InboxDueText(text: nil) }
        guard let day = InboxGrouping.dueDay(raw, calendar: calendar) else { return InboxDueText(text: raw) }
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let weekEnd = calendar.dateInterval(of: .weekOfYear, for: today)?.end ?? tomorrow
        func format(_ template: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: locale) ?? template
            return formatter.string(from: day)
        }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: today)
        let dayMonth = format(sameYear ? "dMMM" : "dMMMy")
        if day < today { return InboxDueText(text: day == yesterday ? "Yesterday" : dayMonth, overdue: true) }
        if day == today { return InboxDueText(text: "Today") }
        if day == tomorrow { return InboxDueText(text: "Tomorrow") }
        return InboxDueText(text: day < weekEnd ? format("EEE") : dayMonth)
    }
}

/// The second text of a row, under the title.
public enum InboxRowText {
    /// By source says when the item arrived. By date and No grouping say where it came from: "Added by you" for the user's own item,
    /// else the first source's name, followed by the others ("Chat and Meeting"). `relative` turns the arrival time into text.
    public static func make(mode: InboxGroupingMode, kind: String, others: String?, created: Date, now: Date = Date(),
                            relative: ((Date, Date) -> String)? = nil) -> String {
        if mode == .source { return (relative ?? Self.relativeTime)(created, now) }
        let first = kind == "user" ? "Added by you" : InboxKinds.title(kind)
        return others.map { first + " " + $0 } ?? first
    }

    /// "3 min. ago", "yesterday", with the user's language.
    public static func relativeTime(_ date: Date, _ now: Date) -> String {
        if abs(date.timeIntervalSince(now)) < 60 { return "just now" }
        #if canImport(Darwin)
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
        #else
        return plainRelativeTime(date, now)
        #endif
    }

    /// The English text without `RelativeDateTimeFormatter`, which swift-corelibs-foundation (Linux, Windows) lacks. It is always built so a
    /// test can compare it with the formatter's text on the Mac.
    static func plainRelativeTime(_ date: Date, _ now: Date) -> String {
        let seconds = Int(abs(date.timeIntervalSince(now)))
        let units: [(name: String, seconds: Int)] = [("y", 31_536_000), ("mo", 2_592_000), ("w", 604_800), ("d", 86_400), ("h", 3_600), ("m", 60)]
        let unit = units.first { seconds >= $0.seconds } ?? units[units.count - 1]
        let text = "\(seconds / unit.seconds)\(unit.name)"
        return date <= now ? "\(text) ago" : "in \(text)"
    }
}

/// An open list as the Inbox shows it during one visit: an item the person ticks stays in its group at its place, crossed out, until
/// they leave. The tick itself is written at once, so a quit never loses it. The visit only remembers what to keep drawing.
public struct InboxVisit<Item: Identifiable> where Item.ID == String {
    public private(set) var ticked: [String: Item] = [:]
    /// The old id a reopened item came from, so it sorts exactly where the ticked one stood.
    private var cameFrom: [String: String] = [:]

    public init() {}

    /// The item left the open list. Its snapshot keeps its due and created, so it stays in the same group and place.
    public mutating func tick(_ item: Item) { ticked[item.id] = item }

    /// The item comes back under a new id. It takes the place of the ticked row.
    public mutating func reopened(oldID: String, newItem: Item) {
        ticked[oldID] = nil
        cameFrom[newItem.id] = cameFrom[oldID] ?? oldID
    }

    /// A tick the server refused: the item is open again under its own id.
    public mutating func untick(_ id: String) { ticked[id] = nil }

    /// The person left the Inbox. The ticked rows go.
    public mutating func end() { ticked = [:]; cameFrom = [:] }

    public func isTicked(_ id: String) -> Bool { ticked[id] != nil }

    /// What the list draws.
    public struct List {
        /// The groups with the ticked rows in their places.
        public var groups: [InboxGroup<Item>]
        public var tickedIDs: Set<String>
        /// The open items, without the ticked ones.
        public var openCount: Int

        /// The count a group heading shows, without the ticked rows.
        public func count(of group: InboxGroup<Item>) -> Int { group.items.filter { !tickedIDs.contains($0.id) }.count }
    }

    /// `open` is the open list as the store has it now.
    public func list(open: [Item], mode: InboxGroupingMode, now: Date = Date(), calendar: Calendar = .current, kind: (Item) -> String,
                     due: (Item) -> String?, created: (Item) -> Date, tie: (Item) -> String = { $0.id }) -> List {
        let openIDs = Set(open.map(\.id))
        let kept = ticked.values.filter { !openIDs.contains($0.id) }
        let aliases = cameFrom
        let groups = InboxGrouping.group(open + kept, mode: mode, now: now, calendar: calendar, kind: kind, due: due, created: created,
                                         tie: { aliases[$0.id] ?? tie($0) })
        return List(groups: groups, tickedIDs: Set(kept.map(\.id)), openCount: open.count)
    }

    /// Resolved today leaves out the items ticked during this visit. They join it when the person leaves.
    public func resolvedToday<Row: Identifiable>(_ rows: [Row]) -> [Row] where Row.ID == String { rows.filter { ticked[$0.id] == nil } }
}
