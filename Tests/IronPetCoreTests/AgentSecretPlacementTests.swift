import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetKit

/// Where the secrets ironpet holds go when it starts an agent: the environment of the child, never an argument and never a file.
final class AgentSecretPlacementTests: XCTestCase {
    func testAProviderKeyReachesPiOnlyThroughTheEnvironment() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-secrets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for provider in BuiltinAgentProvider.allCases {
            let key = "sk-fake-\(UUID().uuidString)"
            let secrets = InMemorySecretStore()
            try secrets.set(Data(key.utf8), service: BuiltinAgentKeys.service, account: provider.rawValue)
            let keys = BuiltinAgentKeys(store: secrets)
            let servers = MCPEndpoint.defaultServers(executable: "/usr/bin/true", isolatedRoot: nil)
            let folder = try BuiltinAgent.prepareConfig(provider: provider, servers: servers, root: root)
            let env = try BuiltinAgent.environment(provider: provider, keys: keys, configDirectory: folder)
            XCTAssertEqual(env[provider.environmentVariable], key)
            XCTAssertEqual(env.values.filter { $0 == key }.count, 1, "the key is in one variable")
            // No file ironpet writes for Pi holds the key.
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            XCTAssertFalse(files.isEmpty)
            for file in files {
                XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(key), "\(file.lastPathComponent) holds a key")
            }
            // No agent's launch arguments carry a key: they are fixed by the catalog.
            for agent in AgentCatalog.all + [BuiltinAgent.agent] {
                XCTAssertFalse(agent.args.contains { $0.contains(key) }, "\(agent.id)'s arguments")
            }
        }
    }

    func testTheServersEveryAgentIsGivenCarryNoCredential() {
        let servers = MCPEndpoint.defaultServers(executable: "/Applications/IronPet.app/Contents/MacOS/IronPet", isolatedRoot: nil)
        XCTAssertEqual(servers.compactMap { $0["name"] as? String }, ["ironpet"])
        XCTAssertNil(servers.first?["headers"], "no header that could hold a credential")
        XCTAssertEqual(servers.first?["args"] as? [String], ["mcp"])
        let scoped = MCPEndpoint.jobScoped(servers) + MCPEndpoint.reviewScoped(servers)
        for server in scoped { XCTAssertNil(server["headers"]); XCTAssertEqual(server["args"] as? [String], ["mcp"]) }
    }
}
