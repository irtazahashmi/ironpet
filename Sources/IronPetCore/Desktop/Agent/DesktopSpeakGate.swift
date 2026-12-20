import Foundation

/// The one decision about whether the desktop helper's lines and the reply to a handed-over request are read aloud. With
/// `desktopControl.speakReplies` off, nothing the helper does is spoken and everything still shows as text.
package enum DesktopSpeakGate {
    package enum Origin: Equatable, CaseIterable {
        /// An end notice or the dollar notice of the helper.
        case helperNotice
        /// An approval question or another question card of the helper.
        case helperQuestion
        /// The main agent's reply to a message the helper handed over.
        case handoverReply
        /// The reply to a message the user spoke into voice mode or with the chat's microphone.
        case voiceModeReply
    }

    /// Whether the line is read aloud. A voice-mode reply is not the helper's, so the switch does not touch it.
    package static func speaks(origin: Origin, setting: Bool, context: DesktopEndNotice.SpeakContext) -> Bool {
        switch origin {
        case .voiceModeReply:
            return true
        case .handoverReply:
            return setting
        case .helperNotice, .helperQuestion:
            return setting && context.speechOn && !context.quiet && !context.voiceModeActive && !context.chatReading && !context.startedByChat
        }
    }
}

/// The card that carries a handover reply when the chat window is closed and nothing is read aloud.
package enum DesktopHandoverReplyCard {
    package static let maxCharacters = 280
    package static let tail = "Full reply in the chat."

    /// The first sentences of the reply, at most `maxCharacters`, cut on a sentence end, then the pointer to the chat. Nil for an empty reply.
    package static func text(reply: String) -> String? {
        let flat = reply.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !flat.isEmpty else { return nil }
        var sentences: [String] = []
        var current = ""
        for character in flat {
            current.append(character)
            if ".!?".contains(character) { sentences.append(current.trimmingCharacters(in: .whitespaces)); current = "" }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { sentences.append(current.trimmingCharacters(in: .whitespaces)) }
        var kept = ""
        for sentence in sentences {
            let next = kept.isEmpty ? sentence : kept + " " + sentence
            if next.count > maxCharacters { break }
            kept = next
        }
        if kept.isEmpty { kept = String(flat.prefix(maxCharacters - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}" }
        return kept + "\n" + tail
    }
}
