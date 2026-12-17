import XCTest
@testable import IronPetKit

final class WatchApprovalTests: XCTestCase {
    private struct RecordedDecision: Equatable, Sendable {
        let id: String
        let allow: Bool
        let always: Bool
        let agentId: String?
    }

    private actor FakeApprovalClient: WatchApprovalClient {
        var calls: [RecordedDecision] = []
        var nextError: (any Error)?
        private var gate: CheckedContinuation<Void, Never>?
        private var entered: CheckedContinuation<Void, Never>?
        private var holdNext = false

        func setError(_ error: (any Error)?) {
            nextError = error
        }

        func armHold() {
            holdNext = true
        }

        func waitUntilEntered() async {
            if gate != nil { return }
            await withCheckedContinuation { continuation in
                entered = continuation
            }
        }

        func releaseHold() {
            gate?.resume()
            gate = nil
        }

        func decide(approval id: String, allow: Bool, always: Bool, agentId: String?) async throws {
            calls.append(RecordedDecision(id: id, allow: allow, always: always, agentId: agentId))
            if holdNext {
                holdNext = false
                await withCheckedContinuation { continuation in
                    gate = continuation
                    entered?.resume()
                    entered = nil
                }
            }
            if let error = nextError {
                throw error
            }
        }
    }

    @MainActor
    func testApproveSendsAllowTrueAlwaysFalseAndRemovesPending() async {
        let client = FakeApprovalClient()
        let model = WatchApprovalModel(client: client)
        let first = RemoteApproval(id: "app-1", title: "Run git status", detail: "In ironpet")
        let second = RemoteApproval(id: "app-2", title: "Run swift test")
        model.update([first, second])

        XCTAssertEqual(model.current, first)

        await model.approve(first, agentId: "agent-2")

        let calls = await client.calls
        XCTAssertEqual(calls, [RecordedDecision(id: "app-1", allow: true, always: false, agentId: "agent-2")])
        XCTAssertEqual(model.pending, [second])
        XCTAssertEqual(model.current, second)
        XCTAssertTrue(model.busyIDs.isEmpty)
        XCTAssertNil(model.lastError)
    }

    @MainActor
    func testRejectSendsAllowFalseAlwaysFalseAndRemovesPending() async {
        let client = FakeApprovalClient()
        let approval = RemoteApproval(id: "app-2", title: "Delete temp files", agentId: "agent-1")
        let model = WatchApprovalModel(client: client, pending: [approval])

        await model.reject(approval)

        let calls = await client.calls
        XCTAssertEqual(calls, [RecordedDecision(id: "app-2", allow: false, always: false, agentId: "agent-1")])
        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertNil(model.current)
        XCTAssertTrue(model.busyIDs.isEmpty)
        XCTAssertNil(model.lastError)
    }

    @MainActor
    func testFailureRecordsErrorAndKeepsApprovalPending() async {
        let client = FakeApprovalClient()
        await client.setError(ClientError.transport("offline"))
        let approval = RemoteApproval(id: "app-3", title: "Run deploy")
        let model = WatchApprovalModel(client: client, pending: [approval])

        await model.approve(approval)

        XCTAssertEqual(model.pending, [approval])
        XCTAssertEqual(model.lastError, ClientError.transport("offline").errorDescription)
        XCTAssertTrue(model.busyIDs.isEmpty)

        // A subsequent retry succeeds and clears the error.
        await client.setError(nil)
        await model.approve(approval)

        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertNil(model.lastError)
    }

    @MainActor
    func testDeduplicatesConcurrentTapsOnSameApproval() async {
        let client = FakeApprovalClient()
        await client.armHold()
        let approval = RemoteApproval(id: "app-4", title: "Run rm -rf build")
        let model = WatchApprovalModel(client: client, pending: [approval])

        let firstTap = Task { await model.approve(approval) }
        await client.waitUntilEntered()
        XCTAssertTrue(model.busyIDs.contains(approval.id))

        let duplicateApprove = Task { await model.approve(approval) }
        let duplicateReject = Task { await model.reject(approval) }
        await duplicateApprove.value
        await duplicateReject.value

        await client.releaseHold()
        await firstTap.value

        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first, RecordedDecision(id: "app-4", allow: true, always: false, agentId: nil))
        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertTrue(model.busyIDs.isEmpty)
    }

    func testIronPetClientConformsToWatchApprovalClient() {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:1")!))
        let approvalClient: any WatchApprovalClient = client
        XCTAssertNotNil(approvalClient)
    }
}
