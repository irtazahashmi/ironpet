import Foundation

/// The names and symbols of the places an inbox item can come from, by the kind's raw value (`chat`, `capture`, `meeting`).
public enum InboxKinds {
    public static func title(_ kind: String) -> String {
        switch kind {
        case "email": return "Email"
        case "pr": return "Pull request"
        case "meeting": return "Meeting"
        case "capture": return "Screen capture"
        case "chat": return "Chat"
        case "automation": return "Watcher"
        case "telegram": return "Telegram"
        case "cli": return "CLI"
        case "agent": return "Agent"
        case "user": return "You"
        default: return kind.prefix(1).uppercased() + kind.dropFirst()
        }
    }

    public static func symbol(_ kind: String) -> String {
        switch kind {
        case "chat": return "bubble.left"
        case "telegram": return "paperplane"
        case "meeting": return SharedSymbols.meetings
        case "automation": return SharedSymbols.automations
        case "cli": return "terminal"
        case "agent": return "sparkles"
        case "user": return "person"
        case "capture": return "text.viewfinder"
        case "email": return "envelope"
        case "pr": return "arrow.triangle.pull"
        default: return SharedSymbols.tasks
        }
    }
}

/// A run of items under a small heading inside a group, such as "Yesterday" under No due date.
public struct InboxSubgroup<Item> {
    public var title: String
    public var items: [Item]
}

extension InboxSubgroup: Equatable where Item: Equatable {}

/// The items under one heading: an origin kind, or a due-date bucket. A group with no `heading` is named by its origin kind.
public struct InboxGroup<Item> {
    public var kind: String
    public var items: [Item]
    /// The heading of a due-date group. Nil for an origin group.
    public var heading: String?
    public var iconName: String?
    /// The items of the No due date group split by the day they were added. Empty in every other group.
    public var added: [InboxSubgroup<Item>]

    public init(kind: String, items: [Item], heading: String? = nil, iconName: String? = nil, added: [InboxSubgroup<Item>] = []) {
        self.kind = kind; self.items = items; self.heading = heading; self.iconName = iconName; self.added = added
    }

    public var title: String { heading ?? InboxKinds.title(kind) }
    public var symbol: String { iconName ?? InboxKinds.symbol(kind) }
}

extension InboxGroup: Equatable where Item: Equatable {}

/// How the Inbox list is grouped. The Mac and the iPhone each keep their own choice.
public enum InboxGroupingMode: String, CaseIterable, Sendable {
    case source, date, none

    public var title: String {
        switch self {
        case .source: return "By source"
        case .date: return "By date"
        case .none: return "No grouping"
        }
    }

    public var symbol: String {
        switch self {
        case .source: return "square.stack"
        case .date: return "calendar"
        case .none: return "list.bullet"
        }
    }

    /// Whether the list shows group headings.
    public var showsHeadings: Bool { self != .none }

    /// What the Inbox shows when the person never picked a grouping: By date.
    public static let standard = InboxGroupingMode.date
}

/// Keeps the chosen mode in `UserDefaults` under one key. The Mac and the phone each pass their own defaults, so each remembers its own.
public struct InboxGroupingStore {
    public static let macKey = "inbox.grouping.mac"
    public static let phoneKey = "inbox.grouping.phone"

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String) {
        self.defaults = defaults; self.key = key
    }

    /// The saved mode. A missing or unknown value is By date.
    public var mode: InboxGroupingMode {
        get { defaults.string(forKey: key).flatMap(InboxGroupingMode.init(rawValue:)) ?? .standard }
        nonmutating set { defaults.set(newValue.rawValue, forKey: key) }
    }
}

public enum InboxGrouping {
    /// Groups the open items by origin kind. Inside a group the newest item comes first, and the groups are ordered by their newest
    /// item, so the group that changed last is on top. Items with the same time keep the order of `tie`, larger first.
    public static func group<Item>(_ items: [Item], kind: (Item) -> String, created: (Item) -> Date, tie: (Item) -> String) -> [InboxGroup<Item>] {
        let newestFirst = items.sorted { (created($0), tie($0)) > (created($1), tie($1)) }
        var order: [String] = []
        var groups: [String: [Item]] = [:]
        for item in newestFirst {
            let key = kind(item)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        return order.map { InboxGroup(kind: $0, items: groups[$0] ?? []) }
    }

    /// Groups the items the way `mode` says. By source is `group(_:kind:created:tie:)`. No grouping is one group with every item, newest
    /// first, and the view draws no heading for it. By date is `dateGroups`.
    public static func group<Item>(_ items: [Item], mode: InboxGroupingMode, now: Date = Date(), calendar: Calendar = .current,
                                   kind: (Item) -> String, due: (Item) -> String?, created: (Item) -> Date,
                                   tie: (Item) -> String) -> [InboxGroup<Item>] {
        switch mode {
        case .source:
            return group(items, kind: kind, created: created, tie: tie)
        case .none:
            let newestFirst = items.sorted { (created($0), tie($0)) > (created($1), tie($1)) }
            return newestFirst.isEmpty ? [] : [InboxGroup(kind: "all", items: newestFirst)]
        case .date:
            return dateGroups(items, now: now, calendar: calendar, due: due, created: created, tie: tie)
        }
    }

    /// The due-date buckets, in the order the Inbox shows them.
    public static let dateBuckets = ["Overdue", "Today", "Tomorrow", "This week", "Later", "No due date"]

    private static let bucketSymbols = ["exclamationmark.triangle", "calendar", "calendar", "calendar", "calendar.badge.clock", "tray"]

    /// Groups the items under Overdue, Today, Tomorrow, This week, Later and No due date, and leaves out a bucket with no items. The
    /// day an item is due decides its bucket: before today is Overdue, and after tomorrow it is This week up to the end of the
    /// calendar week, then Later. Inside a bucket the earliest due day comes first, then the newest added. An item with no due date,
    /// or with a due text that is not a `yyyy-MM-dd` date such as "Friday", is under No due date, split by the day it was added
    /// into Today, Yesterday, This week and Older.
    public static func dateGroups<Item>(_ items: [Item], now: Date, calendar: Calendar, due: (Item) -> String?, created: (Item) -> Date,
                                        tie: (Item) -> String) -> [InboxGroup<Item>] {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let weekEnd = calendar.dateInterval(of: .weekOfYear, for: today)?.end ?? tomorrow

        func bucket(_ day: Date) -> Int {
            if day < today { return 0 }
            if day == today { return 1 }
            if day == tomorrow { return 2 }
            return day < weekEnd ? 3 : 4
        }

        var dated: [[(day: Date, item: Item)]] = Array(repeating: [], count: 5)
        var undated: [Item] = []
        for item in items {
            if let text = due(item), let day = dueDay(text, calendar: calendar) {
                dated[bucket(day)].append((day, item))
            } else {
                undated.append(item)
            }
        }
        var result: [InboxGroup<Item>] = []
        for index in 0..<5 where !dated[index].isEmpty {
            let sorted = dated[index].sorted { a, b in
                a.day != b.day ? a.day < b.day : (created(a.item), tie(a.item)) > (created(b.item), tie(b.item))
            }.map(\.item)
            result.append(InboxGroup(kind: "due-\(index)", items: sorted, heading: dateBuckets[index], iconName: bucketSymbols[index]))
        }
        if !undated.isEmpty {
            let newestFirst = undated.sorted { (created($0), tie($0)) > (created($1), tie($1)) }
            let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
            let weekStart = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? yesterday
            var runs: [[Item]] = [[], [], [], []]
            for item in newestFirst {
                let day = calendar.startOfDay(for: created(item))
                runs[day >= today ? 0 : day == yesterday ? 1 : day >= weekStart ? 2 : 3].append(item)
            }
            let titles = ["Today", "Yesterday", "This week", "Older"]
            let subgroups = zip(titles, runs).filter { !$0.1.isEmpty }.map { InboxSubgroup(title: $0.0, items: $0.1) }
            result.append(InboxGroup(kind: "due-5", items: subgroups.flatMap(\.items), heading: dateBuckets[5], iconName: bucketSymbols[5],
                                     added: subgroups))
        }
        return result
    }

    /// The start of the day a `yyyy-MM-dd` text names. Nil for any other text.
    static func dueDay(_ text: String, calendar: Calendar) -> Date? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        var components = DateComponents()
        components.year = year; components.month = month; components.day = day
        guard let date = calendar.date(from: components), calendar.dateComponents([.year, .month, .day], from: date) == components else { return nil }
        return calendar.startOfDay(for: date)
    }

    /// The chat thread id in a source reference such as `chat:7B2F...`. Nil for any other reference.
    public static func chatThread(ref: String) -> String? {
        guard ref.hasPrefix("chat:") else { return nil }
        let id = String(ref.dropFirst("chat:".count))
        return id.isEmpty ? nil : id
    }

    /// The other places an item came from, as the row says them: "and Agent". Nil when there is no other place. A place with the
    /// same name as the first is not repeated.
    public static func otherSources(_ names: [String]) -> String? {
        guard let first = names.first else { return nil }
        var others: [String] = []
        for name in names.dropFirst() where name != first && !others.contains(name) { others.append(name) }
        return others.isEmpty ? nil : "and " + others.joined(separator: ", ")
    }
}

/// The line under an item's title: why the item exists, with the chat it came from as a link, and when it arrived.
public struct InboxOriginLine: Equatable {
    public enum Segment: Equatable {
        case text(String)
        /// The word "chat", which opens the chat thread.
        case chat(thread: String)
    }

    public var segments: [Segment]
    public var symbol: String

    /// `reason` is the reason stored with the item. Without one the line says "From a" and the kind of the first source, such as "From a
    /// chat". With a chat thread, the first word "chat" of the line is the link; a reason that never says "chat" gets it added after.
    public static func make(reason: String?, kind: String, chatThread: String?) -> InboxOriginLine {
        let stored = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = stored.isEmpty ? "From a " + InboxKinds.title(kind).lowercased() : stored
        let symbol = InboxKinds.symbol(kind)
        guard let thread = chatThread else { return InboxOriginLine(segments: [.text(text)], symbol: symbol) }
        if let range = wordRange("chat", in: text) {
            var segments: [Segment] = []
            let before = String(text[..<range.lowerBound]), after = String(text[range.upperBound...])
            if !before.isEmpty { segments.append(.text(before)) }
            segments.append(.chat(thread: thread))
            if !after.isEmpty { segments.append(.text(after)) }
            return InboxOriginLine(segments: segments, symbol: symbol)
        }
        return InboxOriginLine(segments: [.text(text + " in a "), .chat(thread: thread)], symbol: symbol)
    }

    /// The line as plain text, with the time after it: "Found by the inbox scan in a chat between the user and Bunny, 27 Nov, 15:04".
    public func plain(time: String) -> String {
        let words = segments.map { segment -> String in
            switch segment {
            case .text(let text): return text
            case .chat: return "chat"
            }
        }
        return words.joined() + ", " + time
    }

    private static func wordRange(_ word: String, in text: String) -> Range<String.Index>? {
        var from = text.startIndex
        while let range = text.range(of: word, options: [.caseInsensitive], range: from..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex || !text[text.index(before: range.lowerBound)].isLetter
            let afterOK = range.upperBound == text.endIndex || !text[range.upperBound].isLetter
            if beforeOK, afterOK { return range }
            from = range.upperBound
        }
        return nil
    }
}

/// One row of an item page's Sources section.
public struct InboxSourceRow: Equatable {
    public enum Action: Equatable {
        case showChat(thread: String)
        case openURL(URL)
        /// The meeting folder's name, which the Mac opens in its transcripts.
        case openMeeting(folder: String)
        case none
    }

    public var symbol: String
    public var title: String
    public var action: Action
    /// What the link says: "Show chat", "Show meeting", or the address without its scheme.
    public var actionTitle: String?

    public struct Input: Equatable {
        public init(kind: String, ref: String, url: String?, label: String?) {
            self.kind = kind; self.ref = ref; self.url = url; self.label = label
        }

        public var kind: String
        public var ref: String
        public var url: String?
        public var label: String?
    }

    /// One row per source. A source with a web page links to it. A chat source links to its thread and a meeting source to its folder.
    /// A source that names only an id has no link, because an id on its own tells the reader nothing.
    public static func rows(_ sources: [Input]) -> [InboxSourceRow] {
        sources.map { source in
            let title = source.label.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? InboxKinds.title(source.kind)
            let symbol = InboxKinds.symbol(source.kind)
            if let thread = InboxGrouping.chatThread(ref: source.ref), source.kind == "chat" {
                return InboxSourceRow(symbol: symbol, title: title, action: .showChat(thread: thread), actionTitle: "Show chat")
            }
            if let raw = source.url, let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
               url.host?.isEmpty == false {
                return InboxSourceRow(symbol: symbol, title: title, action: .openURL(url), actionTitle: display(url))
            }
            if source.kind == "meeting", source.ref.hasPrefix("/") {
                return InboxSourceRow(symbol: symbol, title: title, action: .openMeeting(folder: (source.ref as NSString).lastPathComponent),
                                      actionTitle: "Show meeting")
            }
            return InboxSourceRow(symbol: symbol, title: title, action: .none, actionTitle: nil)
        }
    }

    /// An address as one short line: the host and the path, with no scheme, query or trailing slash.
    public static func display(_ url: URL) -> String {
        var text = url.host ?? url.absoluteString
        let path = url.path
        if path.count > 1 { text += path.hasSuffix("/") ? String(path.dropLast()) : path }
        return text
    }
}

/// The link on the word "chat" in an item's origin line. A web page cannot open an IronPet chat, so the link has its own scheme, and
/// the page catches it with an `openURL` action and opens the thread.
public enum InboxChatLink {
    public static let scheme = "ironpet-chat"

    public static func url(thread: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "open"
        parts.queryItems = [URLQueryItem(name: "thread", value: thread)]
        return parts.url
    }

    public static func thread(from url: URL) -> String? {
        guard url.scheme == scheme, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let thread = parts.queryItems?.first { $0.name == "thread" }?.value
        return thread?.isEmpty == false ? thread : nil
    }

    /// The origin line and the time as one run of text, with the chat as a link.
    public static func text(_ line: InboxOriginLine, time: String) -> AttributedString {
        var result = AttributedString()
        for segment in line.segments {
            switch segment {
            case .text(let text): result += AttributedString(text)
            case .chat(let thread):
                var link = AttributedString("chat")
                link.link = url(thread: thread)
                result += link
            }
        }
        result += AttributedString(", " + time)
        return result
    }
}
