import AppKit
import IronPetCore

/// Finds an app by name among the running and the installed ones and opens it.
@MainActor
final class LiveDesktopAppLauncher: DesktopAppLauncher {
    private static let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                                  NSHomeDirectory() + "/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]

    private struct Candidate {
        var name: String
        var url: URL
    }

    private static func stripped(_ name: String) -> String {
        name.replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// The running regular and accessory apps (a menu bar app has no Dock icon) and the installed ones, each once.
    private func candidates() -> [Candidate] {
        var list: [Candidate] = []
        var seen = Set<String>()
        func add(_ name: String, _ url: URL) {
            guard seen.insert(url.path).inserted else { return }
            list.append(Candidate(name: name, url: url))
        }
        for running in NSWorkspace.shared.runningApplications {
            let policy: DesktopAppPolicy = running.activationPolicy == .regular ? .regular : running.activationPolicy == .accessory ? .accessory : .prohibited
            guard DesktopAppFilter.accepts(bundleId: running.bundleIdentifier ?? "", policy: policy), !CaptureFloor.deniesApp(running.bundleIdentifier ?? ""),
                  let name = running.localizedName, let url = running.bundleURL else { continue }
            add(name, url)
        }
        for folder in Self.folders {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for item in items where item.hasSuffix(".app") {
                // The name of a password manager never reaches the model, not even in a list of near matches.
                guard !CaptureFloor.deniesApp(item.lowercased().replacingOccurrences(of: " ", with: "")) else { continue }
                add(String(item.dropLast(4)), URL(fileURLWithPath: folder).appendingPathComponent(item))
            }
        }
        return list
    }

    /// Only a name that is the same as an app's apart from case, spaces and punctuation. A partial or uncertain name is not an app yet,
    /// so nothing opens while the user is still speaking.
    func exists(_ name: String) -> Bool { DesktopNameMatch.exact(Self.stripped(name), among: candidates().map(\.name)) != nil }

    func nameContinues(_ name: String) -> Bool {
        let wanted = DesktopNameMatch.normalize(Self.stripped(name))
        guard !wanted.isEmpty else { return false }
        return candidates().contains { candidate in
            let other = DesktopNameMatch.normalize(candidate.name)
            return other.count > wanted.count && other.hasPrefix(wanted)
        }
    }

    func openResult(_ name: String) async -> DesktopAppOpen {
        let all = candidates()
        switch DesktopNameMatch.resolve(Self.stripped(name), candidates: all.map { [$0.name] }) {
        case .match(let index):
            guard let opened = await open(all[index].url) else { return .notFound(closest: [all[index].name]) }
            return .opened(opened)
        case .ambiguous(let indexes): return .ambiguous(indexes.map { all[$0].name })
        case .none(let closest): return .notFound(closest: closest.map { all[$0].name })
        }
    }

    func open(_ name: String) async -> String? {
        let all = candidates()
        guard case .match(let index) = DesktopNameMatch.resolve(Self.stripped(name), candidates: all.map { [$0.name] }) else { return nil }
        return await open(all[index].url)
    }

    private func open(_ url: URL) async -> String? {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        guard let running = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration) else { return nil }
        // The app is in front and has a window when the next tree is read.
        for _ in 0..<40 where NSWorkspace.shared.frontmostApplication?.processIdentifier != running.processIdentifier {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        return url.deletingPathExtension().lastPathComponent
    }
}
