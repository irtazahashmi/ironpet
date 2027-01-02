import XCTest
@testable import IronPetCore

/// `docs/protocol.md` lists every route that reaches a desktop-only gate with its decision, and no Devices row offers a Full control
/// switch, because every paired phone and desktop app has full access.
final class PairedClientRouteTableTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// What a route handler in `RemoteServer.swift` contains when it passes through one of the desktop gates.
    private static let gates = ["desktopHost(", "composioCall(", "connectionsCall(", "isLocalDesktop(", "isSameMachineDesktop(", "host.desktop",
                                "requireSameMachine(", "meetingAudio(", "journalIcon(", "journalCall(", "screenCall(", "desktopOnly", "apiKeysCall("]

    private func read(_ path: String) throws -> String { try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8) }

    /// "GET /v1/prompts/:id" for every registered route whose handler uses a gate.
    private func gatedRoutes(_ source: String) throws -> [String] {
        let registration = try NSRegularExpression(pattern: #"router\.(get|put|post|patch|delete)\("([^"]+)""#)
        let lines = source.components(separatedBy: "\n")
        var starts: [(line: Int, route: String)] = []
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = registration.firstMatch(in: line, range: range), let verb = Range(match.range(at: 1), in: line), let path = Range(match.range(at: 2), in: line) else { continue }
            starts.append((index, "\(line[verb].uppercased()) \(line[path])"))
        }
        var routes: [String] = []
        for (n, start) in starts.enumerated() {
            let end = n + 1 < starts.count ? starts[n + 1].line : lines.count
            // A handler ends at the closing brace of its `addRoutes` function, which sits at four spaces.
            var block: [String] = []
            for line in lines[start.line..<end] {
                if line == "    }" { break }
                block.append(line)
            }
            let text = block.joined(separator: "\n")
            if Self.gates.contains(where: text.contains) { routes.append(start.route) }
        }
        return routes
    }

    private func decisionSection() throws -> [Substring] {
        let doc = try read("docs/protocol.md")
        let start = try XCTUnwrap(doc.range(of: "### Route decisions"))
        let rest = doc[start.upperBound...]
        let end = rest.range(of: "\n## ")?.lowerBound ?? rest.endIndex
        return rest[..<end].split(separator: "\n")
    }

    func testEveryGatedRouteIsInTheRouteTable() throws {
        // The API keys and agent setup routes live in their own files, which `RemoteServer.swift` registers.
        let routes = try gatedRoutes(try read("Sources/IronPetServer/RemoteServer.swift")) + gatedRoutes(try read("Sources/IronPetServer/RemoteAPIKeyRoutes.swift"))
            + gatedRoutes(try read("Sources/IronPetServer/RemoteAgentSetupRoutes.swift"))
        XCTAssertGreaterThan(routes.count, 100, "the scan found the routes")
        let rows = try decisionSection().filter { $0.hasPrefix("| `") }
        let missing = routes.filter { route in !rows.contains { $0.hasPrefix("| `\(route)` |") } }
        XCTAssertEqual(missing, [], "add these routes to the table in docs/protocol.md")
        for row in rows {
            let cells = row.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            XCTAssertGreaterThanOrEqual(cells.count, 4, "\(row)")
            XCTAssertTrue(["open to every paired client", "open to every paired device", "server's computer only"].contains(cells[2]), "\(row)")
            XCTAssertFalse(cells[3].isEmpty, "a decision needs a reason: \(row)")
        }
    }

    func testTheLocalOnlyRoutesAreMarkedAsSuch() throws {
        let rows = try decisionSection().filter { $0.hasPrefix("| `") }
        for route in ["POST /v1/devices/pairing", "POST /v1/devices/revoke-others", "POST /v1/devices/pair-mac"] {
            XCTAssertTrue(rows.contains { $0.hasPrefix("| `\(route)` | server's computer only |") }, route)
        }
        // These answered only the server's computer before every paired phone and desktop app had full access.
        for route in ["PUT /v1/devices/:id/full-control", "POST /v1/devices/short-code", "PUT /v1/devices/:id/screen", "DELETE /v1/devices/:id",
                      "POST /v1/settings/telegram/pending/:id/allow", "POST /v1/automations/:id/approve", "POST /v1/automations/:id/reject",
                      "GET /v1/settings/permissions"] {
            XCTAssertTrue(rows.contains { $0.hasPrefix("| `\(route)` | open to every paired client |") }, route)
        }
    }

    // MARK: Devices rows

    func testNoDevicesRowOffersAFullControlSwitchAndOnlyAMacHasTheCommandsSwitch() {
        let now = Date()
        let desktop = RemoteDevice(id: "pc", name: "Studio PC", created: now, kind: .windows)
        let phone = RemoteDevice(id: "phone", name: "Pixel", created: now, kind: .phone)
        let watch = RemoteDevice(id: "watch", name: "Watch", created: now, kind: .watch)
        let mac = RemoteDevice(id: "mac", name: "Mac mini", created: now, nodeID: "node_m", kind: .mac)
        let outbound = SyncPeerRecord(nodeID: "node_o", name: "Mac B", kind: .mac, direction: .outbound, deviceID: "x", endpoint: URL(string: "https://b.local:1"))
        let devices = [desktop, phone, watch, mac]
        let rows = PairedDevices.rows(devices: devices, peers: [outbound], now: now)
        XCTAssertEqual(rows.count, 5)
        // The Mac peer that paired to this Mac has the switch, and so does the Mac this Mac paired to when it holds a token of this Mac.
        XCTAssertEqual(rows.map { PairedDevices.controlDeviceID(for: $0, devices: devices) }, [nil, nil, nil, "mac", nil])
        let source = (try? String(contentsOf: Self.root.appendingPathComponent("Sources/IronPet/Remote/RemoteSettings.swift"), encoding: .utf8)) ?? ""
        XCTAssertFalse(source.isEmpty)
        XCTAssertFalse(source.contains("Toggle(\"Full control\""))
    }
}
