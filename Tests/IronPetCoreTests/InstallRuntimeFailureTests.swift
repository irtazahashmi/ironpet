import Foundation
import XCTest
@testable import IronPetCore

private struct FailingFetcher: ReleaseFetcher {
    func data(from url: URL) async throws -> Data { throw ClaudeAgentError.server("HTTP 404") }
    func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL { throw ClaudeAgentError.server("HTTP 404") }
}

/// The chat's Install button: a failed install shows its reason in the chat and keeps the offer.
@MainActor
final class InstallRuntimeFailureTests: XCTestCase {
    func testAFailedClaudeCodeInstallShowsTheReasonAndKeepsTheOffer() async throws {
        let session = ChatSession(restore: false)
        session.setAgent(try XCTUnwrap(AgentCatalog.agent(id: ClaudeAgent.id)))
        let setup = ClaudeAgentSetup(fetcher: FailingFetcher(), runtimeNeeded: { _ in true },
                                     executableLookup: { nil }, userExecutableLookup: { nil })
        session.claudeSetup = setup
        session.offerRuntime(for: "Claude Code")
        session.installRuntime()
        for _ in 0..<200 where session.installingRuntime || setup.state == .notInstalled { try await Task.sleep(nanoseconds: 10_000_000) }
        guard case .failed(let why) = setup.state else { return XCTFail("the install should fail, state: \(setup.state)") }
        XCTAssertFalse(why.isEmpty)
        XCTAssertNotNil(session.runtimeOffer, "Install works again")
        XCTAssertTrue(session.items.contains { if case .error(let text) = $0.kind { return text == why } else { return false } })
    }
}
