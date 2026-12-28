import Foundation

/// What the answer of `POST /v1/server/import-keys` says. Names only (`service/account`), never a value.
package struct KeyImportReport: Equatable, Sendable {
    /// Keys now in the server's own item that came from the Swift app's items.
    package var imported: [String] = []
    /// Items the user refused or the Keychain could not read. They stay in the Swift app and the user enters them again.
    package var refused: [String] = []
    /// How many legacy items of the Swift app were asked for (each can show its own dialog).
    package var legacyPrompts = 0

    package init(imported: [String] = [], refused: [String] = [], legacyPrompts: Int = 0) {
        self.imported = imported
        self.refused = refused
        self.legacyPrompts = legacyPrompts
    }

    package var json: [String: Any] { ["imported": imported, "refused": refused, "legacy_prompts": legacyPrompts] }
}

/// The one-time move of the Swift Mac app's saved keys into the server's own store. The server on a Mac supplies one.
package protocol KeyImporting: Sendable {
    /// How many Keychain dialogs the import will show: the combined item, plus each legacy item still in the Swift app. Zero once done.
    func expectedPrompts() -> Int
    /// Runs the import. Blocks, and may show Keychain dialogs, so call it off the main thread.
    func run() -> KeyImportReport
}
