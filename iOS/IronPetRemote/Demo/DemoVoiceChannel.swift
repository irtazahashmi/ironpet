import Foundation
import IronPetKit

/// The voice socket of demo mode. The audio stays on the phone and is dropped. When a recording ends it answers with a fixed transcript,
/// and in `send` mode posts it to the demo chat as a real Mac does. There is no speech: a spoken reply ends with `tts.end` alone, which
/// lets voice mode listen again.
// @unchecked Sendable: `ttsOn` and `modes` are only touched while `lock` is held.
final class DemoVoiceChannel: VoiceChannel, @unchecked Sendable {
    private let mac: DemoMac
    private let lock = NSLock()
    private var ttsOn = false
    private var modes: [String: VoiceMode] = [:]
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation

    init(mac: DemoMac) {
        self.mac = mac
        (stream, continuation) = AsyncThrowingStream.makeStream()
        mac.onSpokenReplyFinished = { [continuation] in continuation.yield(.text(VoiceServerMessage.ttsEnd(reply: "demo-spoken").json)) }
    }

    func send(text: String) async throws {
        switch VoiceClientMessage.parse(text) {
        case .ttsEnable(let on): lock.lock(); ttsOn = on; lock.unlock()
        case .start(let id, let mode): lock.lock(); modes[id] = mode; lock.unlock()
        case .cancel(let id): lock.lock(); modes[id] = nil; lock.unlock()
        case .end(let id):
            lock.lock()
            let mode = modes.removeValue(forKey: id), spoken = ttsOn
            lock.unlock()
            continuation.yield(.text(VoiceServerMessage.transcript(id: id, text: DemoData.voiceTranscript).json))
            if mode == .send { mac.sendSpoken(DemoData.voiceTranscript, spoken: spoken) }
        case .ttsSpeak(let item): continuation.yield(.text(VoiceServerMessage.ttsEnd(reply: item).json))
        case .ttsStop, nil: break
        }
    }

    func send(binary: Data) async throws {}

    func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }

    func close() { continuation.finish() }
}
