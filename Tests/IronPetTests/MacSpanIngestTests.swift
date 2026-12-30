import XCTest
@testable import IronPetKit
@testable import IronPetMacServer
@testable import IronPetCore

/// A Mac server counts the active time a desktop app on another computer sends, with the computer's name, as a Windows or Linux server does.
final class MacSpanIngestTests: XCTestCase {
    private func service(enabled: Bool) -> CaptureService {
        let database = Database.open(path: nil, migrations: CaptureStore.migrations + TimeLedger.migrations).database
        var deps = CaptureService.Dependencies()
        deps.screenLocked = { false }
        let config = Config.ScreenCapture(enabled: enabled)
        return CaptureService(store: CaptureStore(database: database), config: { config }, dependencies: deps)
    }

    private func span(_ id: String, app: String = "com.example.notes") -> ClientSpan {
        ClientSpan(id: id, start: Date().addingTimeInterval(-600), end: Date().addingTimeInterval(-60), app: app, appName: "Notes", title: "Budget")
    }

    func testSpansLandInTheLedgerWithTheComputersName() throws {
        let mac = service(enabled: true)
        XCTAssertEqual(try mac.ingest(spans: [span("dev1:s1"), span("dev1:s2", app: "com.1password.1password")], device: "Work laptop"), 1, "the password manager is skipped")
        let rows = mac.ledger.spans(since: Date().addingTimeInterval(-3600), until: Date())
        XCTAssertEqual(rows.map(\.id), ["dev1:s1"])
        XCTAssertEqual(rows.first?.device, "Work laptop")
        try mac.pause(for: 600)
        XCTAssertEqual(try mac.ingest(spans: [span("dev1:s3")], device: "Work laptop"), 0, "a pause stops spans too")
    }

    func testWithCaptureOffTheMacKeepsNoSpans() throws {
        let mac = service(enabled: false)
        XCTAssertEqual(try mac.ingest(spans: [span("dev1:s1")], device: "Work laptop"), 0)
        XCTAssertTrue(mac.ledger.spans(since: .distantPast, until: Date()).isEmpty)
    }
}
