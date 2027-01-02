import Foundation

extension RemoteServer {
    /// Moves the frames of one socket: reads the device's messages into `receive`, and writes what `frames` yields through `write`.
    /// It returns when either side ends, after it cancels the other. `finish` ends `frames` when reading stops, so a closed or failed
    /// read also ends the write loop. A write error ends the write loop. `afterWrites` runs in the writer's task once that loop ends.
    nonisolated static func pump<Frame: Sendable>(
        inbound: WebSocketInbound,
        maxSize: Int,
        frames: AsyncStream<Frame>,
        finish: @escaping @Sendable () -> Void,
        receive: @escaping @Sendable (WebSocketMessage) async -> Void,
        write: @escaping @Sendable (Frame) async throws -> Void,
        afterWrites: @escaping @Sendable () -> Void = {}
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    for try await message in inbound.messages(maxSize: maxSize) { await receive(message) }
                } catch {}
                finish()
            }
            group.addTask {
                for await frame in frames {
                    do { try await write(frame) } catch { break }
                }
                afterWrites()
            }
            await group.next()
            group.cancelAll()
        }
    }
}
