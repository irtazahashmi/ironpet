import Foundation

extension DesktopAgentTools {
    /// A picture of one element, a region or a window, put on the clipboard or kept in a temporary file. It sends nothing.
    static let capture = DesktopToolDef(
        name: "capture",
        description: "Take a picture of something to paste or attach. Give id (an element of the latest tree), window (from list_windows), or x, y, width, height in pixels of the latest screenshot. With none of them it pictures the front window. "
            + "The picture goes on the clipboard (paste with cmd+v), or only into a temporary file with to=\"file\". label is a few words for what it shows, such as \"chart\". "
            + "seconds records a video of that many seconds, default 3, at most 30: it is an .mp4 with no sound, and the clipboard holds the file. "
            + "The result gives the file path and a small copy to check. Password fields are painted black in a picture, a video is refused when one is in view, and nothing is sent.",
        properties: ["id": ["type": "integer", "description": "element id from the latest tree"],
                     "window": ["type": "string", "description": "a window from list_windows, such as w2"],
                     "x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"],
                     "to": ["type": "string", "enum": ["clipboard", "file"], "description": "default clipboard"],
                     "label": ["type": "string", "description": "a few words, such as chart"],
                     "seconds": ["type": "integer", "description": "records a video of this many seconds instead of a picture, default 3, at most 30"]],
        required: [])
}

extension DesktopCaptureRequest {
    package static let defaultSeconds = 3
    package static let maxSeconds = 30

    /// The length of the recording the call asks for. Nil when it has no `seconds` and so wants a picture. A value that cannot be read gives
    /// 3, a value under 1 gives 1, and a value over 30 gives 30 with `tooLong` set so the result can say so.
    package static func seconds(from args: [String: Any]) -> (seconds: Int, tooLong: Bool)? {
        guard let raw = args["seconds"], !(raw is NSNull) else { return nil }
        let number = DesktopToolCall.number(raw) ?? (raw as? String).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard let number, number.isFinite else { return (defaultSeconds, false) }
        if number > Double(maxSeconds) { return (maxSeconds, true) }
        return (max(1, Int(number.rounded())), false)
    }
}

extension DesktopAgentPrompt {
    /// The line of the "How to work" list that tells how to put a picture into a message or document.
    static let captureLine = """
    - To put a picture of something into a message or document, capture it (an element by id, a window, or a region of the latest screenshot), paste with cmd+v or use the app's attach control, \
    then check that the attachment shows. Attaching is not sending: call done without sending unless the user said to send. If the app takes no attachment, say so in done with the file path.
    """
}

/// The words the pill and the log use for a capture.
package enum DesktopCaptureText {
    private static func clean(_ label: String?) -> String {
        let flat = (label ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > 40 ? String(flat.prefix(39)) + "\u{2026}" : flat
    }

    package static func stepTitle(label: String?) -> String {
        let shown = clean(label)
        return shown.isEmpty ? "Capturing a picture" : "Capturing the \(shown)"
    }

    package static func line(label: String) -> String { "Captured the \(clean(label).isEmpty ? "picture" : clean(label))" }

    package static func recordedLine(seconds: Int, label: String) -> String {
        let shown = clean(label)
        return "Recorded \(seconds) s of \(shown.isEmpty ? "the screen" : shown)"
    }

    package static func recordingStatus(seconds: Int) -> String { "Recording \(seconds) s\u{2026}" }

    package static func refusal(_ reason: String) -> String { "Not captured: \(reason)" }
}
