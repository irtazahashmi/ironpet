import Foundation

// The chat logic the Mac and the phone share: block markdown, long-message collapse, tool steps, notices and the follow state.
// The Mac target imports these, so a change here changes both chats.

// MARK: Markdown blocks

/// Block-level markdown for agent replies: headings, lists, quotes, code blocks, tables and rules. Inline markdown inside a block is
/// left for the view, which hands it to `AttributedString(markdown:)`.
public enum ChatMarkdown {
    public struct ListItem: Equatable, Sendable {
        public var indent: Int
        public var marker: String
        public var text: String

        public init(indent: Int, marker: String, text: String) { self.indent = indent; self.marker = marker; self.text = text }

        /// `- [ ] todo` and `- [x] done` draw as checkboxes.
        public var task: (done: Bool, text: String)? {
            for (prefix, done) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where text.hasPrefix(prefix) {
                return (done, String(text.dropFirst(prefix.count)))
            }
            return nil
        }

        public static func == (a: Self, b: Self) -> Bool { a.indent == b.indent && a.marker == b.marker && a.text == b.text }
    }

    public enum Block: Equatable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case list(ordered: Bool, items: [ListItem])
        case quote(String)
        /// `closed` is false while a reply is still streaming the block.
        case code(language: String?, text: String, closed: Bool)
        case table(header: [String], rows: [[String]])
        case rule
    }

    public static func parse(_ text: String) -> [Block] {
        parseDetailed(text.replacingOccurrences(of: "\r\n", with: "\n")).blocks
    }

    /// A blank line the parser met between blocks, not inside a fenced code block. Parsing the text after it from a fresh
    /// state gives the same blocks as parsing the whole text, so everything before it can be cached.
    struct Boundary: Equatable {
        /// Blocks finished before the blank line.
        var blockCount: Int
        /// UTF-8 bytes from the start of the text to the end of the blank line, including its newline.
        var utf8End: Int
    }

    /// `parse` for text whose line endings are already `\n`, with the top-level blank lines it passed.
    static func parseDetailed(_ text: String) -> (blocks: [Block], boundaries: [Boundary]) {
        let lines = text.components(separatedBy: "\n")
        var blocks: [Block] = []
        var boundaries: [Boundary] = []
        var paragraph: [String] = []
        var i = 0
        var consumed = 0
        var scanned = 0

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                flush()
                // The last line has no newline after it, so it ends no boundary.
                if i + 1 < lines.count {
                    while scanned <= i { consumed += lines[scanned].utf8.count + 1; scanned += 1 }
                    boundaries.append(Boundary(blockCount: blocks.count, utf8End: consumed))
                }
                i += 1
                continue
            }
            if let fence = fence(trimmed) {
                flush()
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                var closed = false
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        closed = true
                        i += 1
                        break
                    }
                    body.append(lines[i])
                    i += 1
                }
                blocks.append(.code(language: language.isEmpty ? nil : language, text: body.joined(separator: "\n"), closed: closed))
                continue
            }
            if let heading = heading(trimmed) {
                flush()
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }
            if isRule(trimmed) {
                flush()
                blocks.append(.rule)
                i += 1
                continue
            }
            if trimmed.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                flush()
                let header = cells(trimmed)
                var rows: [[String]] = []
                i += 2
                while i < lines.count {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    guard !row.isEmpty, row.contains("|") else { break }
                    var cells = cells(row)
                    if cells.count < header.count { cells += Array(repeating: "", count: header.count - cells.count) }
                    rows.append(Array(cells.prefix(header.count)))
                    i += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }
            if trimmed.hasPrefix(">") {
                flush()
                var quoted: [String] = []
                while i < lines.count {
                    let next = lines[i].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix(">") else { break }
                    var content = next.dropFirst()
                    if content.hasPrefix(" ") { content = content.dropFirst() }
                    quoted.append(String(content))
                    i += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
                continue
            }
            if let first = listItem(line) {
                flush()
                var items = [first]
                i += 1
                while i < lines.count {
                    if let item = listItem(lines[i]) {
                        items.append(item)
                    } else if !lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
                              lines[i].hasPrefix("  ") || lines[i].hasPrefix("\t") {
                        // An indented line that is not a new item continues the previous one.
                        items[items.count - 1].text += " " + lines[i].trimmingCharacters(in: .whitespaces)
                    } else {
                        break
                    }
                    i += 1
                }
                let ordered = first.marker.first?.isNumber == true
                blocks.append(.list(ordered: ordered, items: items))
                continue
            }
            paragraph.append(trimmed)
            i += 1
        }
        flush()
        return (blocks, boundaries)
    }

    /// The inline markdown of one block: bold, italic, code spans, strikethrough and links. Record ids in the text become record links.
    public static func inline(_ text: String) -> AttributedString {
        #if canImport(Darwin)
        RecordLinks.link((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
        #else
        // swift-foundation on Linux cannot parse Markdown, so the common inline markers are stripped and the text carries no styling.
        AttributedString(stripInlineMarkers(text))
        #endif
    }

    /// The diagram source of a closed ```mermaid block, or nil for any other block. An open fence is still streaming and draws as code.
    public static func mermaidSource(of block: Block) -> String? {
        guard case .code(let language, let text, let closed) = block, closed, language?.lowercased() == "mermaid" else { return nil }
        return text
    }

    /// The text each block draws, in order, for search. Closed mermaid diagrams render as an image and have none.
    public static func segments(of block: Block) -> [String] {
        func shown(_ markdown: String) -> String { String(inline(markdown).characters) }
        switch block {
        case .heading(_, let text), .paragraph(let text), .quote(let text):
            return [shown(text)]
        case .list(_, let items):
            return items.map { shown($0.task?.text ?? $0.text) }
        case .code(_, let text, _):
            return mermaidSource(of: block) != nil ? [] : [text]
        case .table(let header, let rows):
            return (header + rows.flatMap { $0 }).map(shown)
        case .rule:
            return []
        }
    }

    public static func segments(of text: String) -> [String] {
        parse(text).flatMap { segments(of: $0) }
    }

    #if !canImport(Darwin)
    private static let inlineMarkers: [(pattern: String, template: String)] = [
        (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),
        (#"`([^`]+)`"#, "$1"),
        (#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#, "$2"),
        (#"~~(?=\S)(.+?)(?<=\S)~~"#, "$1"),
        (#"\*(?=\S)([^*]+?)(?<=\S)\*"#, "$1"),
    ]

    private static func stripInlineMarkers(_ text: String) -> String {
        var result = text
        for (pattern, template) in inlineMarkers {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            result = expression.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
        }
        return result
    }
    #endif

    /// True for blocks that draw as running text. The Mac draws a run of them as one text view.
    public static func isTextBlock(_ block: Block) -> Bool {
        switch block {
        case .heading, .paragraph, .list, .quote: return true
        case .code, .table, .rule: return false
        }
    }

    private static func fence(_ trimmed: String) -> String? {
        for marker in ["```", "~~~"] where trimmed.hasPrefix(marker) {
            let run = trimmed.prefix { $0 == marker.first }
            return String(run)
        }
        return nil
    }

    private static func heading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        return (hashes.count, rest.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#")).trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") else { return false }
        let parts = cells(trimmed)
        return !parts.isEmpty && parts.allSatisfy { cell in
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return !core.isEmpty && core.allSatisfy { $0 == "-" }
        }
    }

    private static func cells(_ row: String) -> [String] {
        var row = row.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func listItem(_ line: String) -> ListItem? {
        let expanded = line.replacingOccurrences(of: "\t", with: "    ")
        let spaces = expanded.prefix { $0 == " " }.count
        let rest = expanded.dropFirst(spaces)
        var marker = ""
        if let first = rest.first, "-*+".contains(first) {
            marker = String(first)
        } else {
            let digits = rest.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count <= 3 else { return nil }
            let after = rest.dropFirst(digits.count).first
            guard after == "." || after == ")" else { return nil }
            marker = String(digits) + "."
        }
        let afterMarker = rest.dropFirst(marker.first?.isNumber == true ? marker.count : 1)
        guard afterMarker.first == " " else { return nil }
        return ListItem(indent: spaces / 2, marker: marker, text: afterMarker.trimmingCharacters(in: .whitespaces))
    }
}

// MARK: Long messages

/// Decides how much of a long user message the transcript draws, with the Mac's limits.
public enum ChatMessageCollapse {
    /// A message collapses when it has more than this many characters or lines.
    public static let maxCharacters = 1_500
    public static let maxLines = 30
    /// A collapsed message shows at most this many characters and lines of its start.
    public static let previewCharacters = 600
    public static let previewLines = 12

    public struct Preview: Equatable, Sendable {
        public init(text: String, hiddenCharacters: Int) {
            self.text = text
            self.hiddenCharacters = hiddenCharacters
        }

        public let text: String
        /// Counted in UTF-16 units, which is O(1) for the text length. It matches the character count for plain text.
        public let hiddenCharacters: Int
    }

    /// The visible start of `text`, or nil when the message is short enough to draw in full.
    public static func preview(of text: String) -> Preview? {
        let head = text.prefix(maxCharacters + 1)
        let overCharacters = head.count > maxCharacters
        // Over the line limit means more than maxLines lines, so text must follow the maxLines-th line break.
        var overLines = false
        var newlines = 0
        for index in head.indices where head[index].isNewline {
            newlines += 1
            if newlines == maxLines {
                overLines = text.index(after: index) < text.endIndex
                break
            }
        }
        guard overCharacters || overLines else { return nil }

        var cut = text.prefix(previewCharacters)
        if cut.count == previewCharacters, !text.dropFirst(previewCharacters).isEmpty {
            // Back up to a line break, else a space, unless that would discard most of the preview.
            let floor = previewCharacters / 2
            if let index = cut.lastIndex(where: \.isNewline), cut.distance(from: cut.startIndex, to: index) >= floor {
                cut = cut[..<index]
            } else if let index = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: index) >= floor {
                cut = cut[..<index]
            }
        }
        var lines = 0
        if let index = cut.firstIndex(where: { if $0.isNewline { lines += 1 }; return lines >= previewLines }) {
            cut = cut[..<index]
        }
        let shown = String(cut)
        return Preview(text: shown, hiddenCharacters: max(0, text.utf16.count - shown.utf16.count))
    }
}

// MARK: Tool steps

/// Consecutive tool steps draw as one folded line, and every other item draws alone.
public enum RemoteTranscriptGroup: Identifiable, Equatable, Sendable {
    case item(RemoteChatItem)
    /// A run of tool steps. Its id is the first step's id when the run is made. A run that older steps join keeps the id it had
    /// (`RemoteTranscriptGrouper`), so the row stays the same row and stays expanded.
    case tools([RemoteChatItem], id: String)

    public var id: String {
        switch self {
        case .item(let item): return item.id
        case .tools(_, let id): return id
        }
    }

    public static func make(_ items: [RemoteChatItem]) -> [RemoteTranscriptGroup] {
        ChatToolRuns.split(items, isTool: { $0.kind == "tool" }).map { run in
            run.isTool ? .tools(run.items, id: run.items[0].id) : .item(run.items[0])
        }
    }
}

/// Keeps the groups of a transcript between updates and regroups only the items that changed. A streamed reply changes the last
/// item, and an older page adds items at the front. Neither one needs the 2,000 loaded items grouped again.
public struct RemoteTranscriptGrouper: Sendable {
    public private(set) var groups: [RemoteTranscriptGroup] = []
    private var items: [RemoteChatItem] = []
    /// How many items went through `RemoteTranscriptGroup.make` since the grouper was made. Tests read it.
    public private(set) var itemsGrouped = 0

    public init() {}

    /// The groups of `new`. Items before the first change and after the last one keep their groups, except that the groups next to
    /// the change are made again, because a run of tool steps may grow or end there.
    public mutating func update(_ new: [RemoteChatItem]) -> [RemoteTranscriptGroup] {
        if new == items { return groups }
        var prefix = 0
        let shared = min(items.count, new.count)
        while prefix < shared, items[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shared - prefix, items[items.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }

        // The old items that stay as they are, as ranges of groups. `first` is the group holding the item before the change,
        // `last` the group holding the item after it. Both are made again.
        var starts: [Int] = []
        starts.reserveCapacity(groups.count)
        var running = 0
        for group in groups {
            starts.append(running)
            running += group.count
        }
        func group(holding index: Int) -> Int {
            var low = 0, high = starts.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if starts[mid] <= index { low = mid } else { high = mid - 1 }
            }
            return low
        }
        let firstGroup = prefix > 0 && !groups.isEmpty ? group(holding: prefix - 1) : 0
        let oldChangedEnd = items.count - suffix
        let lastGroupEnd = suffix > 0 && !groups.isEmpty ? group(holding: oldChangedEnd) + 1 : groups.count
        let from = prefix > 0 && !groups.isEmpty ? starts[firstGroup] : 0
        let toOld = lastGroupEnd >= groups.count ? items.count : starts[lastGroupEnd]
        let toNew = toOld + (new.count - items.count)
        let region = Array(new[from..<toNew])
        itemsGrouped += region.count
        // A run of tool steps that grew at its front or whose first step changed keeps the id of the old run it came from.
        var oldRuns: [String: String] = [:]
        for group in groups[firstGroup..<lastGroupEnd] {
            guard case .tools(let steps, let id) = group else { continue }
            for step in steps where oldRuns[step.id] == nil { oldRuns[step.id] = id }
        }
        // An old id goes to one new run only. A run that split in two leaves the second part with its own first step's id.
        var claimed = Set<String>()
        let made = RemoteTranscriptGroup.make(region).map { group -> RemoteTranscriptGroup in
            guard case .tools(let steps, _) = group, let kept = steps.lazy.compactMap({ oldRuns[$0.id] }).first, claimed.insert(kept).inserted else { return group }
            return .tools(steps, id: kept)
        }
        groups.replaceSubrange(firstGroup..<lastGroupEnd, with: made)
        items = new
        return groups
    }
}

extension RemoteTranscriptGroup {
    /// How many items the group holds.
    var count: Int {
        switch self {
        case .item: return 1
        case .tools(let items, _): return items.count
        }
    }
}

/// The one rule for folding consecutive tool steps into a run. The Mac's `TranscriptGroup` and the phone's
/// `RemoteTranscriptGroup` both build on it, over their own item types.
public enum ChatToolRuns {
    public struct Run<Item> {
        public let isTool: Bool
        public let items: [Item]
    }

    /// Consecutive items where `isTool` holds become one run. Every other item is a run of one. `skip` drops items that draw nothing.
    public static func split<Items: Sequence>(_ items: Items, isTool: (Items.Element) -> Bool,
                                              skip: (Items.Element) -> Bool = { _ in false }) -> [Run<Items.Element>] {
        var runs: [Run<Items.Element>] = []
        var tools: [Items.Element] = []
        for item in items where !skip(item) {
            if isTool(item) {
                tools.append(item)
            } else {
                if !tools.isEmpty { runs.append(Run(isTool: true, items: tools)); tools = [] }
                runs.append(Run(isTool: false, items: [item]))
            }
        }
        if !tools.isEmpty { runs.append(Run(isTool: true, items: tools)) }
        return runs
    }
}

/// The line above a run of tool steps: "Ran 3 commands, read 2 files", or the step in flight.
public enum ChatToolSteps {
    public enum State: Equatable, Sendable { case running, failed, done }

    public static func state(_ steps: [RemoteChatItem]) -> State {
        state(steps.map { ($0.text ?? "", $0.ok) })
    }

    /// A step with `ok == nil` is still running, `false` failed.
    public static func state(_ steps: [(text: String, ok: Bool?)]) -> State {
        if steps.contains(where: { $0.ok == nil }) { return .running }
        if steps.contains(where: { $0.ok == false }) { return .failed }
        return .done
    }

    /// While collapsed and a step is still in flight, the header shows that step. Otherwise it counts the steps by kind.
    public static func header(_ steps: [RemoteChatItem], expanded: Bool) -> String {
        header(steps.map { ($0.text ?? "", $0.ok) }, expanded: expanded)
    }

    public static func header(_ steps: [(text: String, ok: Bool?)], expanded: Bool) -> String {
        if !expanded, let running = steps.last(where: { $0.ok == nil }) { return singleLine(running.text) }
        var counts: [(verb: String, noun: String, count: Int)] = []
        for step in steps {
            let (verb, noun) = kind(of: step.text)
            if let i = counts.firstIndex(where: { $0.verb == verb }) { counts[i].count += 1 } else { counts.append((verb, noun, 1)) }
        }
        let parts = counts.map { "\($0.verb) \($0.count) \($0.noun)\($0.count == 1 ? "" : "s")" }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Flattens line breaks into single spaces for one-line previews and headers.
    public static func singleLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// Wraps `text` in a CommonMark inline code span using enough backticks that embedded backticks never break parsing.
    public static func inlineCode(_ text: String) -> String {
        var longest = 0
        var run = 0
        for character in text {
            if character == "`" {
                run += 1
                if run > longest { longest = run }
            } else {
                run = 0
            }
        }
        let fence = String(repeating: "`", count: longest + 1)
        let needsPadding = text.hasPrefix("`") || text.hasSuffix("`")
            || (text.hasPrefix(" ") && text.hasSuffix(" ") && text.contains(where: { $0 != " " }))
        return needsPadding ? "\(fence) \(text) \(fence)" : "\(fence)\(text)\(fence)"
    }

    /// Renders a tool summary as inline markdown, preserving line breaks inside code spans (CommonMark turns line breaks
    /// inside backtick spans into spaces, which would flatten expanded multiline commands).
    public static func inline(_ summary: String) -> AttributedString {
        guard summary.contains("\n"), let (prefix, body) = splitTrailingCodeSpan(summary) else {
            return ChatMarkdown.inline(summary)
        }
        var result = ChatMarkdown.inline(prefix)
        var code = AttributedString(body)
        #if canImport(Darwin)
        code.inlinePresentationIntent = .code
        #endif
        result.append(code)
        return result
    }

    /// Splits `"Ran \`multi\\nline\`"` (including multi-backtick fences) into its leading text and unescaped code body.
    private static func splitTrailingCodeSpan(_ text: String) -> (prefix: String, body: String)? {
        guard text.hasSuffix("`"), let open = text.firstIndex(of: "`") else { return nil }
        var closeStart = text.endIndex
        while closeStart > open, text[text.index(before: closeStart)] == "`" {
            closeStart = text.index(before: closeStart)
        }
        let fenceLen = text.distance(from: closeStart, to: text.endIndex)
        guard fenceLen > 0 else { return nil }
        let fence = String(repeating: "`", count: fenceLen)
        guard text[open...].hasPrefix(fence) else { return nil }
        let bodyStart = text.index(open, offsetBy: fenceLen)
        guard bodyStart < closeStart else { return nil }
        var body = String(text[bodyStart..<closeStart])
        if body.count >= 2, body.hasPrefix(" "), body.hasSuffix(" "), body.contains(where: { $0 != " " }) {
            body = String(body.dropFirst().dropLast())
        }
        return (String(text[..<open]), body)
    }

    static func kind(of summary: String) -> (String, String) {
        let first = summary.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
        switch first {
        case "ran": return ("ran", "command")
        case "read": return ("read", "file")
        case "edited", "wrote", "created": return ("edited", "file")
        case "deleted": return ("deleted", "file")
        case "searched", "grepped", "listed", "found": return ("searched", "time")
        default: return ("used", "tool")
        }
    }
}

// MARK: Notices

/// A system notice: the first line is the label, and the rest shows when the row is expanded.
public struct ChatNotice: Equatable, Sendable {
    public let label: String
    public let detail: String

    public init(_ text: String) {
        label = text.components(separatedBy: "\n").first ?? text
        detail = String(text.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: Following the end

/// Whether the transcript follows new content, and whether to offer "Jump to latest". Only the reader's own scrolling unpins.
/// Content that grows, a window resize or a viewport that shrinks for the keyboard moves the distance from the bottom without the
/// reader scrolling. The Mac reports `userDriven` itself through `geometryChanged`; the phone has no such signal and uses `measure`.
public struct TranscriptFollowState: Equatable, Sendable {
    public private(set) var pinned = true
    /// New content arrived below the viewport while the reader was scrolled up.
    public private(set) var newBelow = false
    private var lastContentHeight: Double?
    private var lastViewportHeight: Double?

    public static let bottomTolerance = 24.0

    public init() {}

    /// `userDriven`: a finger is dragging the scroll view. Without it, a change counts as the reader's only when the content and the
    /// viewport kept their size and the distance from the bottom still grew.
    public mutating func measure(contentHeight: Double, viewportHeight: Double, distanceFromBottom: Double, userDriven: Bool = false) {
        let atBottom = distanceFromBottom <= Self.bottomTolerance
        let sameSize = contentHeight == lastContentHeight && viewportHeight == lastViewportHeight
        if atBottom {
            pinned = true
        } else if userDriven || sameSize {
            pinned = false
        }
        lastContentHeight = contentHeight
        lastViewportHeight = viewportHeight
        if pinned { newBelow = false }
    }

    /// The Mac's form of `measure`: the scroll view says whether the reader is driving it (drag, wheel, trackpad or coasting).
    public mutating func geometryChanged(distanceFromBottom: Double, userDriven: Bool) {
        let atBottom = distanceFromBottom <= Self.bottomTolerance
        if userDriven {
            pinned = atBottom
        } else if atBottom {
            pinned = true
        }
        if pinned { newBelow = false }
    }

    /// The app scrolled the reader to a place in the history, such as a find match.
    public mutating func leftTheEnd() { pinned = false }

    /// Sending a message jumps to the end and follows from there.
    public mutating func sent() {
        pinned = true
        newBelow = false
    }

    public mutating func jumpedToLatest() { sent() }

    /// New items or streamed text arrived. `readerSent`: the change is a message the reader just sent from here.
    /// `newContent` is false for a change that adds nothing to read, such as the agent finishing.
    public mutating func contentArrived(readerSent: Bool, newContent: Bool = true) {
        if readerSent { sent() }
        if !pinned && newContent { newBelow = true }
    }
}
