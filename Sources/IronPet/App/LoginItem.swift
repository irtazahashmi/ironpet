import Foundation
import IronPetCore
import ServiceManagement

/// What the app needs from the login item. The onboarding step takes it as a value so tests use a fake, because
/// `SMAppService` registers only a signed, installed app.
protocol LoginItemService {
    var isEnabled: Bool { get }
    func register() throws
    func unregister() throws
}

struct SystemLoginItemService: LoginItemService {
    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
}

/// Starts ironpet when the user logs in. Chosen in the onboarding window; Settings and the pet's menu toggle it.
enum LoginItem {
    static var isEnabled: Bool { SystemLoginItemService().isEnabled }

    static func set(_ enabled: Bool) {
        do {
            try SystemLoginItemService().set(enabled)
        } catch {
            NSLog("ironpet: could not \(enabled ? "enable" : "disable") launch at login: \(error)")
        }
    }

    /// The System Settings page where macOS lists login items.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!
}

extension LoginItemService {
    func set(_ enabled: Bool) throws {
        if enabled { try register() } else { try unregister() }
    }
}
