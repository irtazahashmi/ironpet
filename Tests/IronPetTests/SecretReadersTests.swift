import XCTest

/// S18: the processes that run beside the app (`ironpet mcp`, `automations`, `notifications`, `inbox`, `memory`, `skills`) never open
/// the secret store, so they cannot cause a second Keychain prompt. They talk to the running app over its socket.
final class SecretReadersTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testTheSeparateProcessEntryPointsRunBeforeThePlatformIsBuilt() throws {
        let main = try source("Sources/IronPet/main.swift")
        let cut = try XCTUnwrap(main.range(of: "MainActor.assumeIsolated { PetAPI.live"))
        let before = String(main[..<cut.lowerBound])
        for command in ["automations", "notifications", "inbox", "memory", "skills", "mcp"] {
            XCTAssertTrue(before.contains("\"\(command)\""), "\(command) exits before the app starts")
        }
        for word in ["Platform", "SecretStore", "Keychain", "secrets"] {
            XCTAssertFalse(before.contains(word), "main.swift touches \(word) before those commands exit")
        }
    }

    func testTheCommandLineClientsNeverNameASecretStore() throws {
        for file in ["Automations/AutomationMCP.swift", "Memory/MemoryMCP.swift", "Notifications/NotificationMCP.swift", "Tasks/TaskMCP.swift",
                     "Skills/SkillInstaller.swift"] {
            let code = try source("Sources/IronPetCore/\(file)")
            for word in ["SecretStore", "CombinedSecretStore", "SecItem", "platform.secrets", "VoiceKey", "BuiltinAgentKeys"] {
                XCTAssertFalse(code.contains(word), "\(file) reads secrets through \(word)")
            }
        }
    }

    func testOnlyTheAppOpensTheCombinedItem() throws {
        let adapter = try source("Sources/IronPet/Platform/Mac/MacAppInfo.swift")
        XCTAssertTrue(adapter.contains("CombinedSecretStore(backing: KeychainSecretStore()"), "the Mac platform wraps the Keychain once")
        let keychain = try source("Sources/IronPet/Platform/Mac/KeychainSecretStore.swift")
        XCTAssertFalse(keychain.contains("SecItemDelete(match(service, account) as CFDictionary)\n        var item"), "set updates in place, never delete then add")
    }
}
