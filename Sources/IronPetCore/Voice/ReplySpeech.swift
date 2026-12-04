import Foundation
import IronPetKit

/// How a voice mode reply is read aloud: the agent is told to keep it brief, and every complete sentence of every message it
/// writes during the turn is spoken while the turn goes on.
package enum ReplySpeech {
    /// Appended to the prompt of a turn whose reply is read aloud. The prompt stored in the chat does not hold it.
    package static let note = "[Your response is read out loud to the user, so keep it very brief, so it feels like a natural conversation. Narrate your progress in short spoken lines. Acknowledge the request right away, for example \"Okay, I need to check a few things\". After each command or lookup, say briefly what you found and what you do next. When a message arrives while you work, say you got it and when you will handle it, for example \"Got it, I'll look at that after I finish this\".]"

    package static func prompt(_ prompt: String, on: Bool) -> String {
        on ? prompt + "\n\n" + note : prompt
    }

    /// Cuts the text of one message into the sentences to speak, as the text streams in. A sentence is returned once, when it is
    /// complete. Markdown is cleaned as `SpeechText` cleans it, and fenced code is skipped. Call `finish()` when the message
    /// ends (a tool call starts, or the turn ends) to get the sentence that never got its closing punctuation. A sentence is
    /// returned once the character after its closing punctuation has arrived.
    package struct Stream {
        /// The line being written. Earlier lines are complete and already handled.
        private var line = ""
        /// How many sentences of `line` were already returned.
        private var returned = 0
        private var inCode = false

        package init() {}

        package mutating func add(_ text: String) -> [String] {
            line += text
            var parts = line.components(separatedBy: "\n")
            line = parts.removeLast()
            var out: [String] = []
            for complete in parts {
                out += sentences(in: complete, final: true)
                returned = 0
            }
            out += sentences(in: line, final: false)
            return out
        }

        package mutating func finish() -> [String] {
            let out = sentences(in: line, final: true)
            line = ""
            returned = 0
            inCode = false
            return out
        }

        /// The sentences of `text` not returned yet. `text` is the whole current line.
        private mutating func sentences(in text: String, final: Bool) -> [String] {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if final { inCode.toggle() }
                return []
            }
            guard !inCode else { return [] }
            var all = SpeechText.completeSentences(text, final: final).sentences
            // A full stop at the very end of the text may be the start of "e.g.", "3.5" or a link's address, so it counts only once
            // whatever follows it has arrived. The end of the message, or of the line, settles it.
            if !final, let last = SpeechText.stripMarkup(text).last, !last.isWhitespace, ".!?".contains(last) { all = Array(all.dropLast()) }
            let fresh = Array(all.dropFirst(returned))
            returned = final ? 0 : all.count
            return fresh
        }
    }
}
