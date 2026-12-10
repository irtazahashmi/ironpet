import Foundation

/// The rules that keep a field's text while the script draws the view again. The field sends each text it holds, and the next view
/// can carry that text back in `value`. That is an echo and must not replace what the person has typed since. A `value` the field
/// never sent is the script changing the text, such as a Clear button, and replaces it.
public struct DashboardInputEcho: Equatable {
    /// What the field sent and the script has not shown back yet, oldest first.
    private var sent: [String] = []
    /// A text the script set. Putting it in the field would send it straight back, so the next change with this text is skipped once.
    private var adopted: String?

    public init() {}

    /// The field's text changed to `text`. True when it should be sent to the script.
    public mutating func typed(_ text: String) -> Bool {
        if adopted == text { adopted = nil; return false }
        adopted = nil
        sent.append(text)
        if sent.count > 50 { sent.removeFirst(sent.count - 50) }
        return true
    }

    /// A view came back with `value`, and the field holds `current`. Returns the text the field should take, or nil to keep it.
    public mutating func shown(_ value: String, current: String) -> String? {
        if let echoed = sent.lastIndex(of: value) {
            sent.removeFirst(echoed + 1)
            return nil
        }
        sent.removeAll()
        guard value != current else { return nil }
        adopted = value
        return value
    }
}
