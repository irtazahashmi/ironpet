import Foundation
@testable import IronPetCore

/// A key poster for tests. It reads the events back as the one stroke they make, so a test can assert on "cmd+t" and not on six events,
/// and it hands typed text over as it is. Events with no key (media keys) go to `onEvents`.
final class StrokePoster: DesktopKeyPoster {
    var sent: [[DesktopKeyEvent]] = []
    private let stroke: (DesktopKeyStroke) -> Bool
    private let text: (String) -> Bool
    var onEvents: (([DesktopKeyEvent]) -> Bool)?

    init(stroke: @escaping (DesktopKeyStroke) -> Bool = { _ in true }, text: @escaping (String) -> Bool = { _ in true }) {
        self.stroke = stroke
        self.text = text
    }

    func post(_ events: [DesktopKeyEvent]) -> Bool {
        sent.append(events)
        guard let down = events.first(where: { $0.kind == .key && $0.down }) else { return onEvents?(events) ?? true }
        return stroke(Self.stroke(code: down.keyCode, flags: down.flags))
    }

    func type(_ value: String) -> Bool { text(value) }

    private static let names: [String] = {
        let named = ["return", "tab", "space", "delete", "escape", "forwarddelete", "home", "end", "pageup", "pagedown", "left", "right", "down", "up",
                     "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"]
        let letters = "abcdefghijklmnopqrstuvwxyz0123456789=-[];',./`\\".map { String($0) }
        return named + letters
    }()

    /// The stroke a key code and flags make, with the label `DesktopKeys` would give it.
    static func stroke(code: UInt16, flags: DesktopKeyFlags) -> DesktopKeyStroke {
        for name in names {
            guard case .success(let base) = DesktopKeys.parse(name), base.keyCode == code else { continue }
            var parts: [String] = []
            if flags.contains(.maskCommand) { parts.append("cmd") }
            if flags.contains(.maskShift) { parts.append("shift") }
            if flags.contains(.maskAlternate) { parts.append("opt") }
            if flags.contains(.maskControl) { parts.append("ctrl") }
            return DesktopKeyStroke(keyCode: code, flags: flags, label: (parts + [base.label]).joined(separator: "+"))
        }
        return DesktopKeyStroke(keyCode: code, flags: flags, label: "key\(code)")
    }
}
