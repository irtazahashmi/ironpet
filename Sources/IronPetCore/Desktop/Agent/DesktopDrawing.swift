import Foundation

/// One thing to draw, already in screen points (the accessibility space, y down from the first display's top-left corner).
package struct DesktopDrawShape: Equatable {
    package enum Kind: String { case box, circle, arrow, underline, line, text }

    package var kind: Kind
    /// Box, circle and underline: the area. Text: the anchor, with no size.
    package var rect: DesktopRect?
    /// Arrow: from, to. Line: the path. Text: nothing.
    package var points: [DesktopPoint]
    /// Short plain text next to the shape, or the text of a text shape.
    package var label: String

    package init(kind: Kind, rect: DesktopRect? = nil, points: [DesktopPoint] = [], label: String = "") {
        self.kind = kind
        self.rect = rect
        self.points = points
        self.label = label
    }

    /// Every point the shape touches, for the overlap checks.
    package var bounds: DesktopRect? {
        var all = points
        if let rect { all += [DesktopPoint(x: rect.x, y: rect.y), DesktopPoint(x: rect.x + rect.width, y: rect.y + rect.height)] }
        guard let first = all.first else { return nil }
        let xs = all.map(\.x), ys = all.map(\.y)
        _ = first
        return DesktopRect(x: xs.min() ?? 0, y: ys.min() ?? 0, width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
    }
}

/// The `draw` tool: parses the shapes the model asked for, puts each at an element's frame or a pixel of the latest screenshot, and
/// applies the limits and exclusions. Drawing changes nothing on the Mac, so it never asks for approval.
package enum DesktopDraw {
    package static let maxShapes = 12
    package static let maxLabels = 4
    package static let maxLabelLength = 40
    package static let maxPoints = 64
    /// Points added around an element's frame.
    package static let padding = 6.0

    package enum Outcome: Equatable {
        case clear
        case draw(shapes: [DesktopDrawShape], notes: [String])
        case failure(String)
    }

    /// Where ids and pixels land. `frames` holds the frame of each element id the call named (nil when the id is unknown), `secure` the
    /// ids of password fields. `pixel` maps a screenshot pixel to a screen point. `avoid` is the area of the confirmation pill.
    package struct Place {
        package var frames: [Int: DesktopRect]
        package var secure: Set<Int>
        package var pixel: (Double, Double) -> DesktopPoint?
        package var avoid: [DesktopRect]

        package init(frames: [Int: DesktopRect], secure: Set<Int> = [], pixel: @escaping (Double, Double) -> DesktopPoint?, avoid: [DesktopRect] = []) {
            self.frames = frames
            self.secure = secure
            self.pixel = pixel
            self.avoid = avoid
        }
    }

    /// The element ids a call names, so the caller can read their frames first.
    package static func ids(in args: [String: Any]) -> [Int] {
        var found: [Int] = []
        for shape in args["shapes"] as? [[String: Any]] ?? [] {
            for key in ["id", "from_id", "to_id"] { if let value = DesktopToolCall.int(shape[key]) { found.append(value) } }
        }
        return found
    }

    package static func resolve(_ args: [String: Any], in place: Place) -> Outcome {
        if args["clear"] as? Bool == true { return .clear }
        guard let raw = args["shapes"] as? [[String: Any]], !raw.isEmpty else { return .clear }
        guard raw.count <= maxShapes else { return .failure("draw takes at most \(maxShapes) shapes. Send fewer.") }
        var shapes: [DesktopDrawShape] = []
        var notes: [String] = []
        var labels = 0
        for (index, item) in raw.enumerated() {
            let number = index + 1
            guard let kind = (item["type"] as? String).flatMap({ DesktopDrawShape.Kind(rawValue: $0.lowercased()) }) else {
                return .failure("shape \(number): type must be box, circle, arrow, underline, line or text.")
            }
            var label = ""
            if let text = item["label"] as? String ?? (kind == .text ? item["text"] as? String : nil) {
                if let clean = cleanLabel(text) {
                    label = clean
                    labels += 1
                } else {
                    notes.append("shape \(number): its text was left out. Labels are short plain text.")
                }
            }
            if kind == .text && label.isEmpty { notes.append("shape \(number): a text shape needs short plain text."); continue }
            if labels > maxLabels { return .failure("draw takes at most \(maxLabels) labels. Send fewer.") }
            switch build(kind, item, label: label, place: place, number: number) {
            case .failure(let message): return .failure(message)
            case .skip(let note): notes.append(note)
            case .shape(let shape):
                if let bounds = shape.bounds, place.avoid.contains(where: { overlaps($0, bounds) }) {
                    notes.append("shape \(number): it would cover the confirmation, so it was left out.")
                } else {
                    shapes.append(shape)
                }
            }
        }
        guard !shapes.isEmpty else { return .failure(notes.isEmpty ? "nothing to draw." : notes.joined(separator: " ")) }
        return .draw(shapes: shapes, notes: notes)
    }

    private struct DrawProblem: Error, ExpressibleByStringInterpolation {
        var message: String
        init(_ message: String) { self.message = message }
        init(stringLiteral value: String) { message = value }
        init(stringInterpolation: DefaultStringInterpolation) { message = String(stringInterpolation: stringInterpolation) }
    }

    private enum Built { case shape(DesktopDrawShape), skip(String), failure(String) }

    private static func build(_ kind: DesktopDrawShape.Kind, _ item: [String: Any], label: String, place: Place, number: Int) -> Built {
        func num(_ key: String) -> Double? { DesktopToolCall.number(item[key]) }
        func element(_ key: String) -> (id: Int, frame: DesktopRect?)? { DesktopToolCall.int(item[key]).map { ($0, place.frames[$0]) } }
        /// A point from an id (the element's centre) or from pixel keys.
        func point(id: String, x: String, y: String) -> Result<DesktopPoint, DrawProblem> {
            if let found = element(id) {
                if place.secure.contains(found.id) { return .failure("shape \(number): that is a password field, so nothing is drawn on it.") }
                guard let frame = found.frame else { return .failure("shape \(number): no element with id \(found.id). Use an id from the latest tree.") }
                return .success(frame.center)
            }
            guard let px = num(x), let py = num(y) else { return .failure("shape \(number): give an id, or x and y of the latest screenshot.") }
            guard let screen = place.pixel(px, py) else { return .failure("shape \(number): take a screenshot of a window first, to give pixels.") }
            return .success(screen)
        }
        /// The area from an id (padded frame) or from a pixel box (x, y, width, height).
        func area() -> Result<DesktopRect, DrawProblem> {
            if let found = element("id") {
                if place.secure.contains(found.id) { return .failure("shape \(number): that is a password field, so nothing is drawn on it.") }
                guard let frame = found.frame else { return .failure("shape \(number): no element with id \(found.id). Use an id from the latest tree.") }
                return .success(DesktopRect(x: frame.x - padding, y: frame.y - padding, width: frame.width + 2 * padding, height: frame.height + 2 * padding))
            }
            guard let px = num("x"), let py = num("y"), let width = num("width"), let height = num("height"), width > 0, height > 0 else {
                return .failure("shape \(number): give an id, or x, y, width and height in pixels of the latest screenshot.")
            }
            guard let first = place.pixel(px, py), let second = place.pixel(px + width, py + height) else {
                return .failure("shape \(number): take a screenshot of a window first, to give pixels.")
            }
            return .success(DesktopRect(x: min(first.x, second.x), y: min(first.y, second.y), width: abs(second.x - first.x), height: abs(second.y - first.y)))
        }
        switch kind {
        case .box, .circle, .underline:
            switch area() {
            case .failure(let message): return .failure(message.message)
            case .success(let rect): return .shape(DesktopDrawShape(kind: kind, rect: rect, label: label))
            }
        case .arrow:
            // The arrow points at its target. Without a start it comes from up and to the left, so it is always visible.
            switch point(id: "to_id", x: "to_x", y: "to_y") {
            case .failure(let message):
                guard element("id") != nil || num("x") != nil else { return .failure(message.message) }
                switch point(id: "id", x: "x", y: "y") {
                case .failure(let inner): return .failure(inner.message)
                case .success(let to): return .shape(DesktopDrawShape(kind: .arrow, points: [DesktopPoint(x: to.x - 70, y: to.y - 50), to], label: label))
                }
            case .success(let to):
                if item["from_id"] == nil, item["from_x"] == nil { return .shape(DesktopDrawShape(kind: .arrow, points: [DesktopPoint(x: to.x - 70, y: to.y - 50), to], label: label)) }
                switch point(id: "from_id", x: "from_x", y: "from_y") {
                case .failure(let message): return .failure(message.message)
                case .success(let from): return .shape(DesktopDrawShape(kind: .arrow, points: [from, to], label: label))
                }
            }
        case .line:
            guard let raw = item["points"] as? [[String: Any]], raw.count >= 2 else { return .failure("shape \(number): a line needs points, a list of {x, y} pixels.") }
            guard raw.count <= maxPoints else { return .failure("shape \(number): a line takes at most \(maxPoints) points.") }
            var path: [DesktopPoint] = []
            for entry in raw {
                guard let px = DesktopToolCall.number(entry["x"]), let py = DesktopToolCall.number(entry["y"]) else { return .failure("shape \(number): each point needs x and y.") }
                guard let screen = place.pixel(px, py) else { return .failure("shape \(number): take a screenshot of a window first, to give pixels.") }
                path.append(screen)
            }
            return .shape(DesktopDrawShape(kind: .line, points: path, label: label))
        case .text:
            switch point(id: "id", x: "x", y: "y") {
            case .failure(let message): return .failure(message.message)
            case .success(let anchor): return .shape(DesktopDrawShape(kind: .text, points: [anchor], label: label))
            }
        }
    }

    private static func overlaps(_ a: DesktopRect, _ b: DesktopRect) -> Bool {
        a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
    }

    /// Words a label may not contain: it must never look like a request from macOS or an app, or ask for a secret.
    private static let blocked = ["password", "passcode", "touch id", "face id", "keychain", "apple id", "macos", "system settings", "allow", "enter your",
                                  "verify", "sign in", "log in", "login", "click here", "http", "www.", ".com", "code"]

    /// The label as one short plain line, or nil when it is empty, too long after trimming, or looks like a system message.
    package static func cleanLabel(_ text: String) -> String? {
        // A control character such as a line break separates words, so it becomes a space before the words are split.
        let spaced = String(String.UnicodeScalarView(text.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if scalar == "\u{202E}" { return nil }
            return CharacterSet.controlCharacters.contains(scalar) ? " " : scalar
        }))
        let plain = spaced
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !plain.isEmpty, plain.count <= maxLabelLength else { return nil }
        let lower = plain.lowercased()
        if blocked.contains(where: { lower.contains($0) }) { return nil }
        return plain
    }
}

/// How long a drawing stays. It clears when the next request starts, on Esc, when the mode is turned off, when the window it was drawn
/// on moves, scrolls away, closes or is no longer in front, and a few seconds after the answer is spoken (or shown, when it is not spoken).
package struct DesktopDrawLife: Equatable {
    package enum Reason: String, Equatable { case expired, windowMoved, windowGone, notFront }

    package static let hold: TimeInterval = 5
    /// Points of window movement that count as a move.
    package static let moveTolerance = 4.0

    private var window: DesktopRect?
    private var app: String
    private var endsAt: Date?

    package init(window: DesktopRect?, app: String) {
        self.window = window
        self.app = app
    }

    /// The answer was said, or shown when nothing is spoken. The drawing stays `hold` seconds more.
    package mutating func answerEnded(at now: Date) { endsAt = now.addingTimeInterval(Self.hold) }

    /// `window` is the frame of the window now in front (nil when there is none) and `frontApp` its app.
    package func check(window now: DesktopRect?, frontApp: String?, at date: Date) -> Reason? {
        if let endsAt, date >= endsAt { return .expired }
        guard let now else { return window == nil ? nil : .windowGone }
        if let frontApp, frontApp != app { return .notFront }
        guard let window else { return nil }
        let t = Self.moveTolerance
        if abs(now.x - window.x) > t || abs(now.y - window.y) > t || abs(now.width - window.width) > t || abs(now.height - window.height) > t { return .windowMoved }
        return nil
    }
}
