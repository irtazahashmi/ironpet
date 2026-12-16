import Foundation

/// One running process of an app, with what is needed to choose among several processes of the same app.
package struct DesktopProcessInfo: Equatable {
    package var pid: Int32
    /// Has a Dock icon. A headless helper that an automation tool starts has none.
    package var regular: Bool
    package var hidden: Bool
    package var frontmost: Bool
    /// When the app last came to the front, if ironpet saw it.
    package var lastActivated: Date?

    package init(pid: Int32, regular: Bool = true, hidden: Bool = false, frontmost: Bool = false, lastActivated: Date? = nil) {
        self.pid = pid
        self.regular = regular
        self.hidden = hidden
        self.frontmost = frontmost
        self.lastActivated = lastActivated
    }
}

/// An app that can be opened by name: a running one, an installed one, or both.
package struct DesktopAppCandidate: Equatable {
    package var name: String
    package var bundleId: String
    /// The app bundle on disk.
    package var path: String
    /// A menu bar app: no Dock icon, but it can be in front.
    package var menuBar: Bool
    /// Empty when the app is not running.
    package var processes: [DesktopProcessInfo]

    package init(name: String, bundleId: String, path: String, menuBar: Bool = false, processes: [DesktopProcessInfo] = []) {
        self.name = name
        self.bundleId = bundleId
        self.path = path
        self.menuBar = menuBar
        self.processes = processes
    }

    package var running: Bool { !processes.isEmpty }

    /// The bundle sits inside another app's bundle (a helper in `X.app/Contents/...`).
    package var insideAnotherApp: Bool {
        path.split(separator: "/").dropLast().contains { $0.hasSuffix(".app") }
    }
}

/// What it takes to bring a running app to the front the way a click on its Dock icon would.
package struct DesktopRunningState: Equatable {
    package var hidden: Bool
    package var regular: Bool
    /// Nil when the windows cannot be counted (no Accessibility access).
    package var windows: Int?
    package var minimised: Int?

    package init(hidden: Bool = false, regular: Bool = true, windows: Int? = nil, minimised: Int? = nil) {
        self.hidden = hidden
        self.regular = regular
        self.windows = windows
        self.minimised = minimised
    }
}

package enum DesktopAppStep: Equatable { case unhide, restoreMinimised, activate, reopen }

package enum DesktopAppChoice {
    package enum Choice: Equatable {
        case match(DesktopAppCandidate)
        case ambiguous([DesktopAppCandidate])
        case none(closest: [DesktopAppCandidate])
    }

    /// The candidates that count for `query`. Apps inside another app's bundle are helpers, so they are dropped unless one is a menu
    /// bar app that the query names exactly. Several copies of one bundle id are one app, and a running copy replaces an installed one
    /// (an app that updates itself runs from another folder than the one in /Applications).
    package static func reduce(_ all: [DesktopAppCandidate], query: String) -> [DesktopAppCandidate] {
        let wanted = DesktopNameMatch.normalize(query)
        let kept = all.filter { !$0.insideAnotherApp || ($0.menuBar && DesktopNameMatch.normalize($0.name) == wanted) }
        var order: [String] = []
        var byKey: [String: DesktopAppCandidate] = [:]
        for candidate in kept {
            let key = candidate.bundleId.isEmpty ? "path:" + candidate.path : candidate.bundleId.lowercased()
            guard var have = byKey[key] else {
                order.append(key)
                byKey[key] = candidate
                continue
            }
            guard candidate.running else { continue }
            if !have.running {
                byKey[key] = candidate
            } else {
                for process in candidate.processes where !have.processes.contains(where: { $0.pid == process.pid }) { have.processes.append(process) }
                byKey[key] = have
            }
        }
        return order.compactMap { byKey[$0] }
    }

    /// An exact name beats a partial one. Several apps are returned only when different apps have the same name, or none is better.
    package static func resolve(_ query: String, among all: [DesktopAppCandidate]) -> Choice {
        let list = reduce(all, query: query)
        switch DesktopNameMatch.resolve(query, candidates: list.map { [$0.name] }) {
        case .match(let index): return .match(list[index])
        case .ambiguous(let indexes): return .ambiguous(indexes.map { list[$0] })
        case .none(let closest): return .none(closest: closest.map { list[$0] })
        }
    }

    /// The process of an app to bring forward. One process is that one. With several, a headless helper never wins, a hidden one only
    /// when all are hidden, then the one in front, then the one used last. Nil when that cannot be told.
    package static func process(among list: [DesktopProcessInfo]) -> Int32? {
        guard list.count > 1 else { return list.first?.pid }
        let real = list.filter(\.regular)
        let visible = real.filter { !$0.hidden }
        let pool = visible.isEmpty ? real : visible
        if pool.count == 1 { return pool[0].pid }
        if let front = pool.first(where: \.frontmost) { return front.pid }
        let used = pool.compactMap { process in process.lastActivated.map { (process, $0) } }.sorted { $0.1 > $1.1 }
        if let latest = used.first, used.count == 1 || latest.1 > used[1].1 { return latest.0.pid }
        return nil
    }

    /// What to do to a running app so the user sees it: show it, restore a minimised window, bring it forward, and when it has no window
    /// at all, ask it to open one the way a click on its Dock icon does.
    package static func steps(for state: DesktopRunningState) -> [DesktopAppStep] {
        var out: [DesktopAppStep] = []
        if state.hidden { out.append(.unhide) }
        if let windows = state.windows, windows > 0, (state.minimised ?? 0) >= windows { out.append(.restoreMinimised) }
        out.append(.activate)
        if state.windows == 0, state.regular { out.append(.reopen) }
        return out
    }

    package static func stripped(_ name: String) -> String {
        name.replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
    }
}

/// The Mac side of opening an app: what is installed and running, and the calls that change it. A fake stands in for it in tests.
@MainActor
package protocol DesktopAppSystem: AnyObject {
    /// Running and installed apps, every copy listed. `DesktopAppChoice` decides which copy counts.
    func candidates() -> [DesktopAppCandidate]
    func state(of pid: Int32) -> DesktopRunningState
    func unhide(_ pid: Int32)
    func restoreMinimised(_ pid: Int32)
    func activate(_ pid: Int32)
    /// The reopen Apple event: what a click on the Dock icon sends. A running app with no window opens one.
    func reopen(_ pid: Int32)
    /// Starts the app bundle and returns its process id, or nil when it did not start.
    func launch(_ path: String) async -> Int32?
    /// Waits a short while for the process to be the app in front.
    func waitForFront(_ pid: Int32) async -> Bool
    /// A short pause after a step, so the window it opens exists when the next tree is read.
    func settle() async
    /// Brings the running process forward the way a launch does (`openApplication` on its own bundle, activating). macOS honours
    /// `NSRunningApplication.activate()` from a background app only some of the time, so this is the first move.
    func openRunning(_ pid: Int32) async
    /// Sets AXFrontmost on the app and raises its window. Needs Accessibility, so it is the second move.
    func raise(_ pid: Int32)
    /// Waits up to `seconds` for the process to be in front.
    func waitForFront(_ pid: Int32, within seconds: Double) async -> Bool
    /// Why the app cannot be in front, only when that was actually checked (full screen, no window on this Space). Nil otherwise.
    func hiddenReason(_ pid: Int32) -> String?
}

extension DesktopAppSystem {
    package func openRunning(_ pid: Int32) async { activate(pid) }
    package func raise(_ pid: Int32) {}
    package func waitForFront(_ pid: Int32, within seconds: Double) async -> Bool { await waitForFront(pid) }
    package func hiddenReason(_ pid: Int32) -> String? { nil }
}

/// Opens an app by name: brings a running copy to the front, or starts the app when it is not running. Never starts a second copy.
@MainActor
package final class DesktopAppOpener {
    private let system: DesktopAppSystem

    package init(system: DesktopAppSystem) { self.system = system }

    /// Only a name that is the same as an app's apart from case, spaces and punctuation. A partial name is not an app yet.
    package func exists(_ name: String) -> Bool {
        let query = DesktopAppChoice.stripped(name)
        return DesktopNameMatch.exact(query, among: DesktopAppChoice.reduce(system.candidates(), query: query).map(\.name)) != nil
    }

    /// Another app's name starts with this one and is longer.
    package func nameContinues(_ name: String) -> Bool {
        let query = DesktopAppChoice.stripped(name)
        let wanted = DesktopNameMatch.normalize(query)
        guard !wanted.isEmpty else { return false }
        return DesktopAppChoice.reduce(system.candidates(), query: query).contains { candidate in
            let other = DesktopNameMatch.normalize(candidate.name)
            return other.count > wanted.count && other.hasPrefix(wanted)
        }
    }

    package func open(_ name: String) async -> DesktopAppOpen {
        let query = DesktopAppChoice.stripped(name)
        switch DesktopAppChoice.resolve(query, among: system.candidates()) {
        case .ambiguous(let list): return .ambiguous(list.map(\.name))
        case .none(let closest): return .notFound(closest: closest.map(\.name))
        case .match(let app):
            if !app.running { return await launch(app) }
            guard let pid = DesktopAppChoice.process(among: app.processes) else {
                return .couldNotOpen("\(app.name) runs as several processes and none is in front or was used last, so it is not clear which one you mean. Name its window.")
            }
            return await bringToFront(pid: pid, name: app.name)
        }
    }

    /// Shows the process, restores its minimised window, brings it forward and gives it a window when it has none. Says plainly when it
    /// is still not in front.
    package func bringToFront(pid: Int32, name: String) async -> DesktopAppOpen {
        for step in DesktopAppChoice.steps(for: system.state(of: pid)) {
            switch step {
            case .unhide: system.unhide(pid)
            case .restoreMinimised: system.restoreMinimised(pid)
            case .activate: await system.openRunning(pid)
            case .reopen:
                system.reopen(pid)
                await system.settle()
            }
        }
        // The first move usually works. When it does not, a second one goes through Accessibility, then the check runs again.
        var front = await system.waitForFront(pid, within: Self.firstWait)
        if !front {
            system.raise(pid)
            front = await system.waitForFront(pid, within: 1.5)
        }
        guard front else {
            let why = system.hiddenReason(pid).map { " It is \($0)." } ?? " macOS did not bring it forward after two tries."
            return .couldNotOpen("\(name) is running but did not come to the front.\(why)")
        }
        await system.settle()
        return .opened(name)
    }

    /// How long the first move gets before the second one starts.
    package static let firstWait = 0.3

    private func launch(_ app: DesktopAppCandidate) async -> DesktopAppOpen {
        guard let pid = await system.launch(app.path) else { return .couldNotOpen("macOS did not start \(app.name).") }
        guard await system.waitForFront(pid) else { return .couldNotOpen("\(app.name) started but did not come to the front.") }
        await system.settle()
        return .opened(app.name)
    }
}
