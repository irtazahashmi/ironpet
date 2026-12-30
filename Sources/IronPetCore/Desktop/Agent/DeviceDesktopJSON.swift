import Foundation

/// Reads the JSON text a desktop app's tool answers with. The text is at most one tool frame (1 MiB), so the parse is short.
/// It lives in a file of its own, with no main-thread marker, so `DeviceDesktopScreen` (main-actor code) holds no JSON call.
enum DeviceDesktopJSON {
    static func object(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func array(_ text: String) -> [[String: Any]]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    }
}
