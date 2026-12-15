import XCTest

/// A recording intent that the system runs in the widget extension has no recorder, so it waits and fails (#977). These tests read the
/// built products: the app and its framework host the recording intents, and the widget extension holds none of them.
final class RecordingIntentHostingTests: XCTestCase {
    private func actions(in bundle: URL) throws -> Set<String> {
        let data = try Data(contentsOf: bundle.appendingPathComponent("Metadata.appintents/extract.actionsdata"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set((json["actions"] as? [String: Any] ?? [:]).keys)
    }

    private var widget: URL { Bundle.main.bundleURL.appendingPathComponent("PlugIns/IronPetWidget.appex") }

    // S5 (#977)
    func testTheWidgetExtensionHoldsNoRecordingIntent() throws {
        let names = try actions(in: widget)
        XCTAssertFalse(names.contains("ToggleRoomRecordingIntent"))
        XCTAssertFalse(names.contains("SetRoomRecordingIntent"))
        XCTAssertTrue(names.contains("StopMeetingRecordingIntent"), "the widget metadata did not parse, so the checks above prove nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: widget.appendingPathComponent("Frameworks/IronPetIntents.framework").path))
        let binary = try Data(contentsOf: widget.appendingPathComponent("IronPetWidget"))
        for symbol in ["15RecordingLaunch", "ToggleRoomRecordingIntent"] {
            XCTAssertNil(binary.range(of: Data(symbol.utf8)), "\(symbol) is compiled into the widget extension")
        }
    }

    // S6 (#977)
    func testTheAppHostsBothRecordingIntents() throws {
        XCTAssertTrue(try actions(in: Bundle.main.bundleURL).contains("ToggleRoomRecordingIntent"))
        let framework = Bundle.main.bundleURL.appendingPathComponent("Frameworks/IronPetIntents.framework")
        XCTAssertTrue(try actions(in: framework).contains("SetRoomRecordingIntent"))
    }
}
