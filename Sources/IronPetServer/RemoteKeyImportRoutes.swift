import Foundation
import IronPetCore

extension RemoteServer {
    /// The take-over of the Swift Mac app's saved keys. Only the desktop app on the server's own computer may ask: the import shows
    /// Keychain dialogs on this Mac and moves secrets, so no other device (and no tunnel to the loopback port) passes.
    func addKeyImportRoutes(to router: Router) {
        router.get("/v1/server/import-keys") { [self] _, context in
            guard let refused = Self.keyImportGate(context) else { return Self.error(401, "unauthorized", "unauthorized") }
            if let refused { return refused }
            guard let importer = await MainActor.run(body: { self.keyImporter }) else { return Self.error(404, "not_found", "this server has no keys to take over") }
            let expected = await Self.offMain { importer.expectedPrompts() }
            return Self.json(200, ["expected_prompts": expected])
        }
        router.post("/v1/server/import-keys") { [self] _, context in
            guard let refused = Self.keyImportGate(context) else { return Self.error(401, "unauthorized", "unauthorized") }
            if let refused { return refused }
            guard let importer = await MainActor.run(body: { self.keyImporter }) else { return Self.error(404, "not_found", "this server has no keys to take over") }
            let report = await Self.offMain { importer.run() }
            return Self.json(200, report.json)
        }
    }

    /// Nil: no device. A response: the caller may not. `.some(nil)`: allowed.
    private nonisolated static func keyImportGate(_ context: RemoteContext) -> Response?? {
        guard let device = context.device else { return nil }
        guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
            return .some(Self.error(403, "forbidden", "only the ironpet desktop app on this computer can take over the saved keys"))
        }
        return .some(nil)
    }

    /// Runs blocking work on a background thread, so a Keychain dialog never holds a thread of the server's event loops.
    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
