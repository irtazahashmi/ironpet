import AVFoundation
import IronPetKit
import UIKit
import XCTest
@testable import IronPetRemote

/// Take Photo: the access decision, and a captured picture attaching like a library photo.
@MainActor
final class CameraTests: XCTestCase {
    private func access(_ status: AVAuthorizationStatus, grants: Bool = false, asked: @escaping () -> Void = {}) -> CameraAccess {
        CameraAccess(isAvailable: { true }, status: { status }, requestAccess: { asked(); return grants })
    }

    func testAuthorizedOpensWithoutAsking() async {
        var asked = false
        let open = await access(.authorized, asked: { asked = true }).canOpen()
        XCTAssertTrue(open)
        XCTAssertFalse(asked)
    }

    /// Moved from the UI test: the menu offers Take Photo where a camera exists, and a simulator without one hides it.
    func testTheAttachMenuListsTakePhotoOnlyWhenACameraExists() {
        let camera = CameraAccess(isAvailable: { true }, status: { .authorized }, requestAccess: { true })
        let none = CameraAccess(isAvailable: { false }, status: { .denied }, requestAccess: { false })
        XCTAssertEqual(AttachMenuRow.rows(canAttachFiles: true, camera: camera), [.photo, .file, .takePhoto])
        XCTAssertEqual(AttachMenuRow.rows(canAttachFiles: true, camera: none), [.photo, .file])
    }

    /// The phone's own agent reads photos only, so its menu has no File row, with or without a camera.
    func testTheAttachMenuHasNoFileRowForAnAgentThatReadsPhotosOnly() {
        let camera = CameraAccess(isAvailable: { true }, status: { .authorized }, requestAccess: { true })
        let none = CameraAccess(isAvailable: { false }, status: { .denied }, requestAccess: { false })
        XCTAssertEqual(AttachMenuRow.rows(canAttachFiles: false, camera: camera), [.photo, .takePhoto])
        XCTAssertEqual(AttachMenuRow.rows(canAttachFiles: false, camera: none), [.photo])
    }

    func testNotDeterminedAsksTheSystemAndFollowsTheAnswer() async {
        var asked = 0
        let allowed = await access(.notDetermined, grants: true, asked: { asked += 1 }).canOpen()
        let refused = await access(.notDetermined, grants: false, asked: { asked += 1 }).canOpen()
        XCTAssertTrue(allowed)
        XCTAssertFalse(refused)
        XCTAssertEqual(asked, 2)
    }

    func testDeniedAndRestrictedDoNotOpenAndDoNotAsk() async {
        var asked = false
        let denied = await access(.denied, grants: true, asked: { asked = true }).canOpen()
        let restricted = await access(.restricted, grants: true, asked: { asked = true }).canOpen()
        XCTAssertFalse(denied)
        XCTAssertFalse(restricted)
        XCTAssertFalse(asked)
    }

    func testCapturedPhotoMakesTheDraftAttachmentALibraryPhotoMakes() async {
        let server = MockIronPetServer()
        try? server.start()
        defer { server.stop() }
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        }
        let camera = ChatModel(client: client, events: events, onUnauthorized: {})
        await camera.attachCapturedPhoto(image)
        let library = ChatModel(client: client, events: events, onUnauthorized: {})
        await library.attachPhotos([{ image.jpegData(compressionQuality: 1) }])

        XCTAssertEqual(camera.attachments.count, 1)
        let taken = camera.attachments[0], picked = library.attachments[0]
        XCTAssertTrue(taken.isImage)
        XCTAssertNotNil(taken.preview)
        XCTAssertEqual(taken.fileName, picked.fileName)
        XCTAssertEqual(taken.contentType, picked.contentType)
        XCTAssertEqual(taken.data, picked.data)
        XCTAssertLessThanOrEqual(taken.data.count, PastedImage.maxBytes)
    }
}
