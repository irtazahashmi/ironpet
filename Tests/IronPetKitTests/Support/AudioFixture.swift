import Foundation
@testable import IronPetKit

enum AudioFixture {
    /// Two seconds of a 220 Hz tone, then two of 330 Hz, as 16 kHz 16-bit PCM.
    static func pcm(seconds: Double = 4) -> Data {
        var samples: [Int16] = []
        for index in 0..<Int(seconds * 16_000) {
            let hz = index < Int(seconds * 8_000) ? 220.0 : 330.0
            samples.append(Int16(sin(Double(index) * 2 * .pi * hz / 16_000) * 8_000))
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func wav(seconds: Double = 4) -> Data { MeetingRecordingFormat.wav(pcm: pcm(seconds: seconds)) }
}
