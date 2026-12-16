import Foundation
import IronPetKit
import Observation

/// How far back the change list reaches. The raw value is what the Mac's `since` takes.
enum ScreenRange: String, CaseIterable, Identifiable {
    case hour = "1h", today = "today", threeDays = "3d"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hour: return "Last hour"
        case .today: return "Today"
        case .threeDays: return "3 days"
        }
    }
}

/// The Screen screen: status, the change list, outlines, search and pause. Everything that came from the Mac lives in this object
/// only: it is never written to disk. The client keeps no URL cache.
@MainActor @Observable
final class ScreenModel: SocketModel {
    private(set) var status: RemoteScreenStatus?
    private(set) var windows: [RemoteScreenWindow] = []
    private(set) var hits: [RemoteScreenHit] = []
    /// What the last search asked for, so an empty result can say so.
    private(set) var searched: String?
    private(set) var captures: [Int: RemoteScreenCapture] = [:]
    /// The Mac answered 403: this device lacks the screen scope, which only the Mac grants.
    private(set) var forbidden = false
    var range: ScreenRange = .today
    var notice: String?

    /// "Nothing captured" is true only after a load that worked and found no changes. A failed load shows nothing here: the strip speaks, or the full-page error when the screen never loaded.
    var showsEmptyState: Bool { loaded && windows.isEmpty && errorMessage == nil && !lastRefreshFailed }

    override func reload() async {
        if let current = await call({ try await self.client.screenStatus() }) { status = current }
        guard !forbidden else { return }
        if let list = await call({ try await self.client.screenChanges(since: self.range.rawValue) }) { windows = list }
    }

    /// Reads through the shared client. A 403 means the scope is off, which the screen explains instead of showing an error line.
    private func call<T>(writing: Bool = false, _ request: () async throws -> T) async -> T? {
        let value = writing ? await run(request) : await read(request)
        if value != nil {
            forbidden = false
            errorMessage = nil
        }
        return value
    }

    override func didFail(_ error: Error) {
        guard case ClientError.api(let status, _, _) = error else { return }
        if status == 403 {
            forbidden = true
            errorMessage = nil
        } else if status == 429 {
            errorMessage = "Too many screen requests. Try again in a few minutes."
        }
    }

    func setRange(_ next: ScreenRange) async {
        range = next
        if let list = await call({ try await self.client.screenChanges(since: next.rawValue) }) { windows = list }
    }

    func search(_ text: String) async {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { hits = []; searched = nil; return }
        if let found = await call({ try await self.client.screenSearch(query) }) {
            hits = found
            searched = query
        }
    }

    func clearSearch() {
        hits = []
        searched = nil
    }

    /// The outline or text of one capture, or nil when the capture is gone.
    func capture(_ id: Int) async -> RemoteScreenCapture? {
        if let held = captures[id] { return held }
        guard let fetched = await call({ try await self.client.screenCapture(id: id) }) else { return nil }
        captures[id] = fetched
        return fetched
    }

    func pause(minutes: Int?) async {
        let result: RemoteScreenStatus?
        if let minutes { result = await call(writing: true) { try await self.client.pauseScreen(minutes: minutes) } } else {
            result = await call(writing: true) { try await self.client.pauseScreenUntilTomorrow() }
        }
        if let result {
            status = result
            notice = "Capture is paused. Resume it on the Mac."
        }
    }
}
