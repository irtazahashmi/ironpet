import Foundation

/// The parts of a request with several parts, such as "put these eight ingredients in the cart". The model writes the list with the
/// `steps` tool and marks parts as it goes. The loop keeps the list, so the pill can show "3 of 8: butter", an ended request can say
/// what is done and what is left, and "continue" can go on from there.
package struct DesktopSteps: Equatable {
    package enum State: Equatable {
        case open
        case done
        case notFound(String)
    }

    package struct Item: Equatable {
        package var text: String
        package var state: State
    }

    package static let maxItems = 40
    package static let maxText = 60

    package private(set) var items: [Item] = []
    /// The part being worked on, 0-based.
    package private(set) var current: Int?

    package init() {}

    package var isEmpty: Bool { items.isEmpty }
    package var doneCount: Int { items.filter { $0.state == .done }.count }
    package var openItems: [Item] { items.filter { $0.state == .open } }
    package var notFoundItems: [Item] { items.filter { if case .notFound = $0.state { return true } else { return false } } }
    /// Every part is done or marked not found.
    package var finished: Bool { !items.isEmpty && openItems.isEmpty }

    /// The part the pill shows: the current one, else the first open one.
    private var shownIndex: Int? {
        if let current, items.indices.contains(current), items[current].state == .open { return current }
        return items.firstIndex { $0.state == .open }
    }

    /// "3 of 8: butter", or nil when there are no steps or none is open.
    package var title: String? {
        guard let index = shownIndex else { return nil }
        return "\(index + 1) of \(items.count): \(items[index].text)"
    }

    /// "5 of 8 done", or nil with no steps.
    package var progress: String? { items.isEmpty ? nil : "\(doneCount) of \(items.count) done" }

    /// Applies one call of the `steps` tool and returns the text the model reads back. A number outside the list is ignored and named.
    package mutating func apply(_ args: [String: Any]) -> String {
        var ignored: [Int] = []
        if let raw = args["items"] as? [Any] {
            let texts = raw.compactMap { ($0 as? String).map(Self.clip) }.filter { !$0.isEmpty }.prefix(Self.maxItems)
            let old = items
            // Sending the list again keeps the marks of parts whose text is the same.
            items = texts.enumerated().map { index, text in
                Item(text: text, state: old.indices.contains(index) && old[index].text == text ? old[index].state : .open)
            }
            current = items.isEmpty ? nil : 0
        }
        let reason = (args["reason"] as? String).map(Self.clip).flatMap { $0.isEmpty ? nil : $0 } ?? "not found"
        for number in Self.numbers(args["done"]) {
            if let index = index(of: number) { items[index].state = .done } else { ignored.append(number) }
        }
        for number in Self.numbers(args["not_found"]) {
            if let index = index(of: number) { items[index].state = .notFound(reason) } else { ignored.append(number) }
        }
        if let number = DesktopToolCall.int(args["current"]) {
            if let index = index(of: number) { current = index } else { ignored.append(number) }
        } else if let now = current, items.indices.contains(now), items[now].state != .open {
            current = items.firstIndex { $0.state == .open }
        }
        var text = items.isEmpty ? "ok, no steps" : "ok, \(progress ?? "")"
        if !ignored.isEmpty { text += ". No such step: " + ignored.map(String.init).joined(separator: ", ") }
        return text
    }

    /// The list for the model, one line per step.
    package var listing: String {
        items.enumerated().map { index, item in
            let mark: String
            switch item.state {
            case .open: mark = "open"
            case .done: mark = "done"
            case .notFound(let reason): mark = reason
            }
            return "\(index + 1). \(item.text) (\(mark))"
        }.joined(separator: "\n")
    }

    /// What is left, in words, or nil when nothing is. Used when the model's own summary leaves it out.
    package func missing(from summary: String) -> String? {
        let said = summary.lowercased()
        // A whole word or phrase, so "milk" is not named by "buttermilk".
        func named(_ text: String) -> Bool {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: text.lowercased()) + "(?![\\p{L}\\p{N}])"
            return said.range(of: pattern, options: .regularExpression) != nil
        }
        func unnamed(_ list: [Item]) -> [String] { list.map(\.text).filter { !named($0) } }
        var parts: [String] = []
        let notFound = unnamed(notFoundItems)
        if !notFound.isEmpty { parts.append("Not found: " + notFound.joined(separator: ", ") + ".") }
        let open = unnamed(openItems)
        if !open.isEmpty { parts.append("Not done: " + open.joined(separator: ", ") + ".") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func index(of number: Int) -> Int? { items.indices.contains(number - 1) ? number - 1 : nil }

    private static func numbers(_ value: Any?) -> [Int] {
        if let list = value as? [Any] { return list.compactMap { DesktopToolCall.int($0) } }
        return DesktopToolCall.int(value).map { [$0] } ?? []
    }

    private static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > maxText ? String(flat.prefix(maxText - 1)) + "\u{2026}" : flat
    }
}
