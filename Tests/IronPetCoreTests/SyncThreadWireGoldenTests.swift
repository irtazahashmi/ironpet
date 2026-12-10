import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// The rows a thread puts in the change log are what a peer on the previous build reads and writes, so they must not change with the
/// storage format (#806, S4). The fixture was produced by the build before paging; this test checks the rows of the same thread
/// through each way a thread reaches the log: a save, and the catch-up that reads a file in the old format.
@MainActor
final class SyncThreadWireGoldenTests: XCTestCase {
    private var dir: URL!
    private var threadsBefore: URL!
    private var database: Database!
    private var files: SyncFiles!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        ThreadStore.directory = dir.appendingPathComponent("threads", isDirectory: true)
        database = try Database(path: nil, migrations: AppMigrations.all)
        files = SyncFiles(database: database)
        SyncFiles.shared = files
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    private func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))! }

    private var thread: ChatThread {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let items: [ChatSession.Item] = [
            .init(id: id(1), kind: .user("Fix the login"), date: date),
            .init(id: id(2), kind: .tool("Read main.swift", ok: true), date: date),
            .init(id: id(3), kind: .assistant("Done.\n\n- one\n- two"), date: date),
            .init(id: id(4), kind: .error("Rate limited"), date: date),
            .init(id: id(5), kind: .notice("Folder changed\nfrom a to b"), date: date),
        ]
        return ChatThread(id: "wire-thread", title: "Fix the login", workspace: "/tmp/work", updatedAt: date, items: items, agent: "claude")
    }

    /// The rows the log holds for the thread: what a peer is sent, without the ids, versions and nodes that differ per install.
    private func rows() throws -> [[String: String]] {
        try database.read { try SyncLog.changes($0) }
            .filter { $0.recordType == SyncLog.chatThread }
            .map { ["record": $0.recordID, "field": $0.field, "op": $0.op.rawValue, "entry": $0.entry ?? "", "value": Self.stable($0.field, $0.value)] }
            .sorted { ($0["field"]! + $0["entry"]!) < ($1["field"]! + $1["entry"]!) }
    }

    /// The value with what differs between installs and runs taken out: the owner's node id and each message's `order` stamp.
    private static func stable(_ field: String, _ value: String) -> String {
        if field == "owner" { return "\"<node>\"" }
        return value.replacingOccurrences(of: #","order":\d+"#, with: "", options: .regularExpression)
    }

    private func golden() throws -> [[String: String]] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sync-thread-wire.json")
        if ProcessInfo.processInfo.environment["UPDATE_GOLDENS"] == "1" {
            let data = try JSONSerialization.data(withJSONObject: try rows(), options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url)
        }
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: String]])
    }

    func testASavedThreadLogsTheRowsThePreviousBuildLogged() async throws {
        ThreadStore.save(thread)
        files.wait()
        let expected = try golden()
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(try rows(), expected)
    }

    func testAFileInTheOldFormatIsCaughtUpWithTheSameRows() async throws {
        try FileManager.default.createDirectory(at: ThreadStore.directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(thread).write(to: ThreadStore.legacyFile("wire-thread"))
        files.catchUpThreads(ThreadStore.directory)
        files.wait()
        XCTAssertEqual(try rows(), try golden())
    }
}
