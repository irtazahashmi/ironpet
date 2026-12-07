import CryptoKit
import IronPetKit
import XCTest

/// Which chat a UI test drives. The transcript tests run on a computer's session by default, and a subclass runs the same steps on a
/// phone session (#710), whose agent is the phone's own.
enum ChatSurface { case mac, phone }

enum PhoneChatFixture {
    /// The id a phone session gives the line a test calls `id`. A phone's lines have UUIDs, so the test's ids map to fixed ones.
    static func uuid(_ id: String) -> String {
        let bytes = Array(Insecure.MD5.hash(data: Data(id.utf8)))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15])).uuidString.lowercased()
    }
}

extension XCUIApplication {
    /// Launches the phone's own chat with these items as its open conversation, and waits for the composer.
    func launchPhoneSession(items: [RemoteChatItem], extra: [String] = [], file: StaticString = #filePath, line: UInt = #line) {
        let lines = items.map { ["id": PhoneChatFixture.uuid($0.id), "kind": $0.kind, "text": $0.text ?? ""] }
        let json = String(data: (try? JSONSerialization.data(withJSONObject: lines)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        launchArguments = ["--preview-sessions", "--preview-mac-unreachable", "--preview-phone-items", json] + extra
        launch()
        XCTAssertTrue(textViews["chat-input"].appears(timeout: 20), "the phone session shows the shared composer", file: file, line: line)
    }
}
