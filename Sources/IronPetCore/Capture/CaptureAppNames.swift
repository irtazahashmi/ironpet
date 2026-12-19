import Foundation

/// The password manager apps by name, as fragments of a lowercase bundle id. `CaptureFloor.appFragments` also holds system apps that
/// are refused for another reason, so a message that names the reason needs this narrower list.
package enum CaptureAppNames {
    package static let passwordManagerFragments = [
        "1password", "onepassword", "bitwarden", "lastpass", "dashlane", "keepersecurity", "keepassxc", "enpass", "me.proton.pass",
        "com.apple.keychainaccess", "com.apple.passwords", "com.okta.mobile", "authy",
    ]
}
