import Foundation

/// Who wrote a message.
package enum MessageAuthor: Equatable, Sendable {
    case user
    case other
    case unknown
}

/// A captured conversation with the user's own messages marked, and who wrote the last message.
package struct AuthoredConversation: Equatable, Sendable {
    /// The conversation text. Every line of the user's messages starts with `ConversationAuthors.userMark`.
    package var text: String
    package var lastAuthor: MessageAuthor
    /// Whether any line carries the mark.
    package var marksUser: Bool
}

/// Reads author labels in a captured conversation and marks the user's messages. Foundation only.
///
/// The labels are the ones the fixtures show: an author on a line of its own with the messages below it (consecutive messages
/// sit under one name), `Name: text`, and `[10:32, 11/18/2026] Name: text`. A name may be followed
/// by a time (OCR). A label counts only when it is the user's own name, has a time, repeats in the conversation, starts the
/// conversation or has more than one word. Text with no label above it has an unknown author.
package enum ConversationAuthors {
    package static let userMark = "[user]"

    private struct Candidate {
        var name: String
        var rest: String?
        var timed: Bool
    }

    package static func read(_ conversation: String, userNames: [String], userAddresses: [String]) -> AuthoredConversation {
        var own = Set((userNames + userAddresses).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        own.insert("you")
        let lines = conversation.components(separatedBy: "\n")
        let candidates = lines.map { candidate($0, own: own) }
        var repeats: [String: Int] = [:]
        for case let found? in candidates { repeats[found.name.lowercased(), default: 0] += 1 }
        let firstIndex = lines.firstIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        var current: MessageAuthor?
        var last = MessageAuthor.unknown
        var marked = false
        var out: [String] = []
        for (index, line) in lines.enumerated() {
            let blank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if line.hasPrefix("Current conversation (") {
                current = nil
                out.append(line)
                continue
            }
            if let found = candidates[index] {
                let isOwn = own.contains(found.name.lowercased())
                let nextIsTime = found.rest == nil && nextLine(after: index, in: lines).map(isTime) == true
                let confident = isOwn || found.timed || nextIsTime || repeats[found.name.lowercased(), default: 0] >= 2
                    || index == firstIndex || found.name.contains(" ")
                if confident { current = isOwn ? .user : .other }
            }
            if blank { out.append(line); continue }
            last = current ?? .unknown
            if current == .user {
                out.append("\(userMark) \(line)")
                marked = true
            } else {
                out.append(line)
            }
        }
        return AuthoredConversation(text: out.joined(separator: "\n"), lastAuthor: last, marksUser: marked)
    }

    private static func nextLine(after index: Int, in lines: [String]) -> String? {
        lines.dropFirst(index + 1).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func isTime(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces)
            .range(of: #"^((today|yesterday|[a-z]+day)[ ,]*)?(.*\bat )?\d{1,2}:\d{2}(\s?[ap]m)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func candidate(_ line: String, own: Set<String>) -> Candidate? {
        var text = line.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        var timed = false
        if text.hasPrefix("["), let close = text.firstIndex(of: "]"), text[text.startIndex..<close].contains(where: \.isNumber) {
            text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            timed = true
        }
        if let colon = text.firstIndex(of: ":") {
            let after = text.index(after: colon)
            let rest = String(text[after...])
            if rest.first == " ", !rest.trimmingCharacters(in: .whitespaces).isEmpty {
                let name = cleaned(String(text[..<colon]))
                if isNameLike(name, own: own) { return Candidate(name: name, rest: rest, timed: timed) }
            }
        }
        if let range = text.range(of: #"\s+\d{1,2}:\d{2}(\s?[AaPp][Mm])?$"#, options: .regularExpression) {
            text = String(text[..<range.lowerBound])
            timed = true
        }
        let name = cleaned(text)
        return isNameLike(name, own: own) ? Candidate(name: name, rest: nil, timed: timed) : nil
    }

    private static func cleaned(_ label: String) -> String {
        var name = label.trimmingCharacters(in: .whitespaces)
        if name.lowercased().hasSuffix(" (you)") { name = String(name.dropLast(6)) }
        return name
    }

    /// One to four words of letters, with a capital letter first. No digits or sentence punctuation.
    /// The user's own names and addresses match without case.
    private static func isNameLike(_ name: String, own: Set<String>) -> Bool {
        if name.lowercased() != "you", own.contains(name.lowercased()) { return true }
        guard !name.isEmpty, name.count <= 40, name.first?.isUppercase == true || name.contains("@") else { return false }
        if name.contains("@") { return !name.contains(" ") }
        let words = name.split(separator: " ")
        return words.count <= 4 && name.allSatisfy { $0.isLetter || " .-'’".contains($0) }
    }
}
