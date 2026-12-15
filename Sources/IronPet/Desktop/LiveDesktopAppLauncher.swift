import AppKit
import IronPetCore

/// Finds an app by name among the running and the installed ones and opens it.
@MainActor
final class LiveDesktopAppLauncher: DesktopAppLauncher {
    private static let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                                  NSHomeDirectory() + "/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]

    func exists(_ name: String) -> Bool { find(name) != nil }

    private func find(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return nil }
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == wanted }), let url = running.bundleURL {
            return url
        }
        var loose: URL?
        for folder in Self.folders {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for item in items where item.hasSuffix(".app") {
                let base = String(item.dropLast(4)).lowercased()
                let url = URL(fileURLWithPath: folder).appendingPathComponent(item)
                if base == wanted { return url }
                if loose == nil, base.hasPrefix(wanted) || base.replacingOccurrences(of: " ", with: "") == wanted.replacingOccurrences(of: " ", with: "") {
                    loose = url
                }
            }
        }
        return loose
    }

    func open(_ name: String) async -> String? {
        guard let url = find(name) else { return nil }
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
