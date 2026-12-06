import XCTest
@testable import IronPetKit

/// #696: an iPhone is named by its model, or by the name the user typed in Settings.
final class PhoneDeviceNameTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() { defaults = UserDefaults(suiteName: "phone-device-name-\(UUID().uuidString)") }

    private func name(_ identifier: String = "iPhone17,1") -> PhoneDeviceName { PhoneDeviceName(defaults: defaults, identifier: { identifier }) }

    /// S1: a new iPhone 16 Pro is named by its model.
    func testTheModelNameComesFromTheHardwareIdentifier() {
        XCTAssertEqual(name("iPhone17,1").current, "iPhone 16 Pro")
        XCTAssertEqual(name("iPhone17,3").current, "iPhone 16")
        XCTAssertEqual(name("iPhone18,4").current, "iPhone Air")
        XCTAssertEqual(name("iPhone14,2").current, "iPhone 13 Pro")
    }

    /// An identifier that is not in the table is "iPhone", never the raw identifier.
    func testAnUnknownIdentifierFallsBackToIPhone() {
        XCTAssertEqual(name("iPhone99,9").current, "iPhone")
        XCTAssertEqual(name("").current, "iPhone")
    }

    /// S2: the typed name replaces the model name, trimmed and cut to 60 characters.
    func testACustomNameReplacesTheModelName() {
        let device = name()
        device.custom = "  Work phone \n"
        XCTAssertEqual(device.current, "Work phone")
        XCTAssertEqual(device.model, "iPhone 16 Pro")
        XCTAssertEqual(name().current, "Work phone", "it is stored, not held by the instance")
        device.custom = String(repeating: "a", count: 80)
        XCTAssertEqual(device.current.count, PhoneDeviceName.maxLength)
    }

    /// S3: clearing the name, or typing only spaces, brings the model name back.
    func testClearingTheCustomNameBringsTheModelNameBack() {
        let device = name()
        device.custom = "Work phone"
        device.custom = ""
        XCTAssertNil(device.custom)
        XCTAssertEqual(device.current, "iPhone 16 Pro")
        device.custom = "Work phone"
        device.custom = "   "
        XCTAssertEqual(device.current, "iPhone 16 Pro")
    }

    /// The simulator reports the Mac's `machine`, so the name comes from the model it simulates.
    func testTheSimulatorResolvesToTheSimulatedModel() {
        XCTAssertEqual(PhoneDeviceName.hardwareIdentifier(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone17,1"]), "iPhone17,1")
        XCTAssertFalse(PhoneDeviceName.hardwareIdentifier(environment: [:]).isEmpty)
    }

    /// S1: pairing sends the name in `device_name`.
    func testPairingSendsTheName() async throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        _ = try await PairingFlow(link: try PairingLink(parsing: server.pairingLink), deviceName: name().current, pollInterval: .milliseconds(10)).run()
        XCTAssertEqual(server.requests.first?.json["device_name"] as? String, "iPhone 16 Pro")
    }
}
