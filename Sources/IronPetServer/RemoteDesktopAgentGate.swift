import Foundation
import NIOCore
import NIOHTTP1
import IronPetCore

extension RemoteServer {
    /// What the voice agent's gate decided: the caller, or the answer that refuses it.
    struct VoiceGate {
        var caller: DesktopAgentCaller?
        var refusal: Response?
    }

    /// Runs `body` with the caller the gate let through, or answers the gate's refusal. An error the body throws reaches the router
    /// unchanged, which answers it as it does for any route.
    nonisolated func desktopAgentCall(_ context: RemoteContext, _ body: (DesktopAgentCaller, IronPetAPI) async throws -> Response) async throws -> Response {
        let gated = await voiceGate(context)
        guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
        return try await body(caller, api)
    }

    /// The gate of every `/v1/desktop-agent` route (`RemoteDesktopHost.voiceAgentAccess`). The desktop app on the server's own computer
    /// passes with no remote calls, except on a server with no adapters of its own (Windows or Linux), where it passes with its tool channel as
    /// another computer does. A desktop app on another computer passes with an open tool channel, and its calls are the
    /// channel's. Everything else answers 403.
    nonisolated func voiceGate(_ context: RemoteContext) async -> VoiceGate {
        guard let device = context.device else { return VoiceGate(refusal: Self.unauthorized()) }
        let local = context.local
        return await MainActor.run { [self] in
            let open = toolChannels.isReachable(deviceID: device.id)
            let throughDevice = api.desktopAgent?.actsThroughDevice ?? false
            switch RemoteDesktopHost.voiceAgentAccess(device, local: local, channelOpen: open, hostActsThroughDevice: throughDevice) {
            case .sameMachineNoChannel:
                return VoiceGate(refusal: Self.error(403, "forbidden", RemoteDesktopHost.channelClosedText))
            case .sameMachine:
                return VoiceGate(caller: DesktopAgentCaller(deviceID: device.id, name: device.name))
            case .remote:
                return VoiceGate(caller: DesktopAgentCaller(deviceID: device.id, name: device.name, remote: ChannelDeviceCalls(channels: toolChannels, device: device)))
            case .refused:
                if device.kind == .windows, !open {
                    return VoiceGate(refusal: Self.error(403, "forbidden", "the desktop app has no open tool channel, so the voice agent cannot act on its computer"))
                }
                return VoiceGate(refusal: Self.error(403, "forbidden", "only the ironpet desktop app can use the voice agent"))
            }
        }
    }
}
