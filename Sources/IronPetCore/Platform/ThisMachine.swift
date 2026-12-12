import Foundation

/// How a message names the computer the host runs on. The Mac app says "the Mac" and keeps saying it. A Windows or Linux host says
/// "this PC" or "this computer", because "the Mac" would send the user to a machine they may not own.
package enum ThisMachine {
    /// The phrase for the platform names `PlatformName.current` returns.
    package static func phrase(platform: String = PlatformName.current) -> String {
        switch platform {
        case "macOS": "the Mac"
        case "Windows": "this PC"
        default: "this computer"
        }
    }

    /// "Do it on the Mac." on a Mac, "Do it on this PC." on Windows.
    package static func doIt(platform: String = PlatformName.current) -> String { "Do it on \(phrase(platform: platform))." }

    package static func signInNeeded(agent: String, platform: String = PlatformName.current) -> String {
        "\(agent) needs you to sign in. \(doIt(platform: platform))"
    }
}
