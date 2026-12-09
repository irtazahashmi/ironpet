import AVFoundation
import Foundation
import IronPetKit
import Testing
@testable import IronPetRemote

@Suite struct VideoPreviewTests {
    @Test func theContentTypesOfTheThreeContainersMapToTheirTypeIdentifiers() {
        #expect(VideoSource.uti(for: "video/mp4") == "public.mpeg-4")
        #expect(VideoSource.uti(for: "video/quicktime") == "com.apple.quicktime-movie")
        #expect(VideoSource.uti(for: "video/x-m4v") == "com.apple.m4v-video")
    }

    @Test func aCodecTheiPhoneCannotDecodeIsNamedInTheError() {
        let error = NSError(domain: AVFoundationErrorDomain, code: AVError.decoderNotFound.rawValue)
        #expect(VideoFailure.message(playerError: error, fetchError: nil) == "This video uses a codec or format the iPhone cannot play.")
    }

    @Test func theMacsReasonWinsOverThePlayersGenericFailure() {
        let fetch = ClientError.api(status: 403, code: "forbidden", message: "the Mac only previews files inside the folders its chat works in")
        let player = NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue)
        #expect(VideoFailure.message(playerError: player, fetchError: fetch) == "The Mac only previews files inside the folders its chat works in")
        #expect(VideoFailure.message(playerError: player, fetchError: nil) == "The video could not be played.")
    }

    @Test func theUnsupportedMessageNamesVideo() {
        #expect(FilePreviewScreen.unsupportedMessage.contains("videos (mp4, mov and m4v)"))
    }

    @Test func aVideoResponseIsAVideoAndNeverText() {
        let preview = RemoteFilePreview(path: "/a/clip.mp4", contentType: "video/mp4", data: Data([0, 0, 0, 0x18]), truncated: false, totalBytes: 500_000_000)
        #expect(preview.isVideo)
        #expect(preview.text == nil)
        #expect(preview.totalBytes == 500_000_000)
    }
}
