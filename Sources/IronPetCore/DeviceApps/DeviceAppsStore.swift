import Foundation

/// Which Mac apps the user connected for agents and which of their tools the user chose to stop being asked about. The file is
/// `~/.ironpet/device-apps.json`. It is not in `Config`, because `SettingsCatalog` offers every `Config` key to agents and only the
/// user may connect an app.
package struct DeviceAppsState: Codable, Equatable, Sendable {
    package struct App: Codable, Equatable, Sendable {
        package var connected = false
        package var allowedTools: [String] = []
        package init(connected: Bool = false, allowedTools: [String] = []) {
            self.connected = connected
            self.allowedTools = allowedTools
        }
    }

    package var calendar = App()
    package var reminders = App()

    package init() {}

    package subscript(app: DeviceApp) -> App {
        get { app == .calendar ? calendar : reminders }
        set { if app == .calendar { calendar = newValue } else { reminders = newValue } }
    }
}

package final class DeviceAppsStore: @unchecked Sendable { // `cached` is touched only under `lock`.
    package static let fileName = "device-apps.json"

    package init(file: URL? = nil) { self.file = file }

    package static func standard() -> DeviceAppsStore { DeviceAppsStore(file: Paths.root.appendingPathComponent(fileName)) }

    private let file: URL?
    private let lock = NSLock()
    private var cached: DeviceAppsState?

    /// A missing or unreadable file means nothing is connected.
    package func load() -> DeviceAppsState {
        lock.withLock { read() }
    }

    package func isConnected(_ app: DeviceApp) -> Bool { load()[app].connected }

    package func isAllowed(_ tool: String, in app: DeviceApp) -> Bool { load()[app].allowedTools.contains(tool) }

    /// Connecting keeps no earlier choices. Disconnecting clears the app's Always allow choices.
    @discardableResult
    package func setConnected(_ app: DeviceApp, _ connected: Bool) -> Bool {
        update { state in
            state[app].connected = connected
            if !connected { state[app].allowedTools = [] }
        }
    }

    @discardableResult
    package func allow(_ tool: String, in app: DeviceApp) -> Bool {
        update { state in
            guard state[app].connected, !state[app].allowedTools.contains(tool) else { return }
            state[app].allowedTools.append(tool)
        }
    }

    private func update(_ change: (inout DeviceAppsState) -> Void) -> Bool {
        lock.withLock {
            var state = read()
            change(&state)
            return write(state)
        }
    }

    private func read() -> DeviceAppsState {
        if let cached { return cached }
        var state = DeviceAppsState()
        if let file, let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(DeviceAppsState.self, from: data) {
            state = decoded
        }
        cached = state
        return state
    }

    private func write(_ state: DeviceAppsState) -> Bool {
        cached = state
        guard let file else { return true }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(Windows)
            try data.write(to: file, options: .atomic)
            #else
            // Same write as `ConnectionStore`: a 0600 temporary file renamed over the old one.
            let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(Self.fileName).\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            guard rename(temporary.path, file.path) == 0 else {
                try? FileManager.default.removeItem(at: temporary)
                return false
            }
            #endif
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            return false
        }
    }
}
