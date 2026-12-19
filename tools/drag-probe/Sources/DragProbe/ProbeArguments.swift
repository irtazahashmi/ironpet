import Foundation
import IronPetCore

/// What DragProbe is asked to do: the drag to try, the centre of the element it starts on, and where the pictures go.
struct ProbeArguments: Equatable {
    static let defaultFolder = URL(fileURLWithPath: "/Users/Shared/pr1092-frames/drag-probe-mac-mini", isDirectory: true)

    var start: DesktopPoint
    var end: DesktopPoint
    var centre: DesktopPoint?
    var folder: URL
    var appName: String

    enum Problem: Error, Equatable, CustomStringConvertible {
        case missing(String)
        case notAPoint(String, String)
        case notAbsolute(String)
        case unknown(String)

        var description: String {
            switch self {
            case .missing(let name): return "\(name) is required."
            case .notAPoint(let name, let value): return "\(name) takes two numbers such as 2577,860, not \"\(value)\"."
            case .notAbsolute(let path): return "--out takes an absolute folder, not \"\(path)\"."
            case .unknown(let option): return "Unknown option \(option)."
            }
        }
    }

    static let usage = "DragProbe --from x,y --to x,y [--centre x,y] [--app name] [--out folder]"

    /// `--from 2577,860 --to 2983,860 [--centre 2610,872] [--app Calendar] [--out /Users/Shared/...]`. Points are in screen points, origin top left.
    static func parse(_ arguments: [String]) -> Result<ProbeArguments, Problem> {
        var values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let option = arguments[index]
            guard ["--from", "--to", "--centre", "--app", "--out"].contains(option) else { return .failure(.unknown(option)) }
            guard index + 1 < arguments.count else { return .failure(.missing(option)) }
            values[option] = arguments[index + 1]
            index += 2
        }
        func point(_ name: String) -> Result<DesktopPoint?, Problem> {
            guard let text = values[name] else { return .success(nil) }
            let parts = text.split(separator: ",", omittingEmptySubsequences: false).map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 2, let x = parts[0], let y = parts[1], x.isFinite, y.isFinite else { return .failure(.notAPoint(name, text)) }
            return .success(DesktopPoint(x: x, y: y))
        }
        guard values["--from"] != nil else { return .failure(.missing("--from")) }
        guard values["--to"] != nil else { return .failure(.missing("--to")) }
        let start: DesktopPoint?, end: DesktopPoint?, centre: DesktopPoint?
        switch point("--from") { case .success(let value): start = value; case .failure(let problem): return .failure(problem) }
        switch point("--to") { case .success(let value): end = value; case .failure(let problem): return .failure(problem) }
        switch point("--centre") { case .success(let value): centre = value; case .failure(let problem): return .failure(problem) }
        var folder = defaultFolder
        if let out = values["--out"] {
            guard out.hasPrefix("/") else { return .failure(.notAbsolute(out)) }
            folder = URL(fileURLWithPath: out, isDirectory: true)
        }
        guard let start, let end else { return .failure(.missing("--from")) }
        return .success(ProbeArguments(start: start, end: end, centre: centre, folder: folder, appName: values["--app"] ?? "Calendar"))
    }
}
