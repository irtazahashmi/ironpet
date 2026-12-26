import Foundation
#if canImport(Combine)
import Combine
#endif
import IronPetKit

extension ConnectAppsModel {
    /// The screen as the live APIs report it.
    @MainActor
    package init(composio: ComposioAPI, connections: ConnectionsAPI, problems: [String: String] = [:], query: String = "", category: String? = nil,
                 expanded: Set<String> = []) {
        var account = ""
        if case .signedIn(let name) = composio.state { account = name }
        self.init(signedIn: composio.isSignedIn, apps: composio.apps, account: account, usesAPIKey: composio.usesAPIKey,
                  connections: connections.connections, problems: problems, query: query, category: category, expanded: expanded)
    }
}

/// Pressing Connect on an app. A direct app goes straight to its own sign-in. A Composio app asks for the Composio sign-in first, in a
/// short step, and then goes on to the app's own page without a second press. The Mac sheet, the onboarding Apps step and a
/// `ironpet://connect/<slug>` link in a chat all drive this one machine.
@MainActor
package final class ConnectFlow: ObservableObject {
    package enum State: Equatable, Sendable {
        case idle
        /// The step that says what Composio is. Only a Composio app with no Composio sign-in gets here.
        case composioStep(String)
        case signingInComposio(String)
        case connectingApp(String)
        /// The app's own page is open in the browser and IronPet waits for the user to approve.
        case waitingForApproval(String)
        case connected(String)
        case failed(String, String)
    }

    /// The words of the Composio step.
    package struct Step: Equatable, Sendable {
        package var title: String
        package var body: String
        package var continueTitle = "Continue with Composio"
        package var apiKeyTitle = "Use an API key"
    }

    @Published package private(set) var state: State = .idle

    private let composio: ComposioAPI
    private let connections: ConnectionsAPI
    private let catalog: ComposioCatalog
    private let browser: () -> ComposioAPI.Browser
    private let open: (URL) -> Void
    private let pollInterval: Duration
    private let timeout: Duration
    private var watching: Task<Bool, Never>?

    package init(composio: ComposioAPI, connections: ConnectionsAPI, browser: @escaping () -> ComposioAPI.Browser, open: @escaping (URL) -> Void,
                 catalog: ComposioCatalog = .shared, pollInterval: Duration = .seconds(3), timeout: Duration = .seconds(180)) {
        self.composio = composio
        self.connections = connections
        self.browser = browser
        self.open = open
        self.catalog = catalog
        self.pollInterval = pollInterval
        self.timeout = timeout
    }

    /// The app the flow is about, or nil while idle.
    package var slug: String? {
        switch state {
        case .idle: return nil
        case .composioStep(let slug), .signingInComposio(let slug), .connectingApp(let slug), .waitingForApproval(let slug), .connected(let slug): return slug
        case .failed(let slug, _): return slug
        }
    }

    package var appName: String { slug.map(catalog.name(of:)) ?? "" }

    /// True while the Composio step is on screen, including the wait for the Composio sign-in.
    package var showsStep: Bool {
        switch state {
        case .composioStep, .signingInComposio: return true
        default: return false
        }
    }

    /// True from the first press until the flow ends, so a second Connect waits.
    package var isBusy: Bool {
        switch state {
        case .idle, .connected, .failed: return false
        default: return true
        }
    }

    /// The step's title, body and button names. Nil outside the step.
    package var step: Step? {
        guard showsStep else { return nil }
        let name = appName
        return Step(title: "Connect \(name) with Composio",
                    body: "Composio is a service that connects apps like \(name) to your agents. Composio holds the access to \(name), not IronPet. Sign in to Composio once, then \(name) opens its own sign-in page.")
    }

    /// One line for the tile or the sheet. It names Composio only on the Composio route.
    package var message: String? {
        let name = appName
        switch state {
        case .idle, .composioStep: return nil
        case .signingInComposio: return "Finish signing in to Composio in your browser…"
        case .connectingApp: return "Opening \(name)…"
        case .waitingForApproval: return "Approve \(name) in your browser…"
        case .connected: return "\(name) is connected."
        case .failed(_, let reason): return reason
        }
    }

    // MARK: Steps

    /// Starts connecting `slug`. Returns when the app is connected, the flow failed, or the Composio step is waiting for the user.
    package func start(_ slug: String) async {
        let slug = slug.lowercased()
        guard !isBusy else { return }
        guard let entry = catalog.entry(slug) else { state = .failed(slug, "IronPet does not know an app called \(slug)."); return }
        switch connections.effectiveRoute(of: slug) {
        case .direct:
            if connections.directConnection(for: slug) != nil { state = .connected(slug); return }
            await connectDirect(entry)
        default:
            if composio.apps.first(where: { $0.slug == slug })?.connected == true, composio.isSignedIn { state = .connected(slug); return }
            if composio.isSignedIn { await connectComposioApp(slug) } else { state = .composioStep(slug) }
        }
    }

    /// "Continue with Composio": the Composio sign-in, then the app's own page.
    package func continueWithComposio() async {
        guard case .composioStep(let slug) = state else { return }
        state = .signingInComposio(slug)
        await composio.signIn(browser: browser())
        // Cancel while waiting leaves the state at idle. Do not bring the flow back.
        guard state == .signingInComposio(slug) else { return }
        if composio.isSignedIn {
            await connectComposioApp(slug)
        } else if let error = composio.error {
            state = .failed(slug, error)
        } else {
            state = .composioStep(slug)
        }
    }

    /// "Use an API key": the user's own Composio key instead of the sign-in.
    package func useAPIKey(_ key: String) async {
        guard case .composioStep(let slug) = state else { return }
        composio.saveAPIKey(key)
        guard composio.isSignedIn else { state = .failed(slug, composio.error ?? "IronPet could not use that API key."); return }
        await composio.refreshApps()
        await connectComposioApp(slug)
    }

    /// Closes the step or stops waiting. Nothing already connected is undone.
    package func cancel() {
        if case .signingInComposio = state { composio.cancelSignIn() }
        watching?.cancel()
        watching = nil
        state = .idle
    }

    /// Clears a finished or failed flow.
    package func dismiss() {
        guard !isBusy else { return }
        state = .idle
    }

    // MARK: Connecting

    private func connectDirect(_ entry: ComposioCatalog.Entry) async {
        state = .connectingApp(entry.slug)
        do {
            try await connections.connectDirect(app: entry.slug, browser: browser())
            state = .connected(entry.slug)
        } catch {
            guard state == .connectingApp(entry.slug) else { return }
            state = .failed(entry.slug, error.localizedDescription)
        }
    }

    private func connectComposioApp(_ slug: String) async {
        state = .connectingApp(slug)
        do {
            switch try await composio.connect(slug) {
            case .connected:
                state = .connected(slug)
            case .link(let url):
                state = .waitingForApproval(slug)
                open(url)
                let task = Task { [composio, pollInterval, timeout] in await composio.watchConnection(slug, every: pollInterval, for: timeout) }
                watching = task
                let approved = await task.value
                watching = nil
                guard state == .waitingForApproval(slug) else { return }
                state = approved ? .connected(slug) : .failed(slug, "\(catalog.name(of: slug)) was not approved in time. Press Connect to try again.")
            }
        } catch {
            guard state == .connectingApp(slug) else { return }
            state = .failed(slug, error.localizedDescription)
        }
    }
}

/// The link a chat shows to connect an app: `ironpet://connect/<slug>`, with the app's catalogue slug.
package enum ConnectLink {
    /// The Settings page the link opens.
    package static let settingsPage = "connections"
    private static let host = "connect"

    package static func url(for slug: String) -> URL? { URL(string: "ironpet://\(host)/\(slug.lowercased())") }

    /// The catalogue slug a connect link names. Nil for any other link, or for an app the catalogue does not list.
    package static func slug(from url: URL, catalog: ComposioCatalog = .shared) -> String? {
        guard url.scheme?.lowercased() == "ironpet", url.host?.lowercased() == host, url.query == nil else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1, let entry = catalog.entry(parts[0]) else { return nil }
        return entry.slug
    }

    /// Opens Settings on Connect apps and starts that app's connect step. Returns false for a link that is not a connect link, so the
    /// caller goes on to other kinds of link.
    @discardableResult
    package static func handle(_ url: URL, catalog: ComposioCatalog = .shared, openSettings: (String) -> Void, start: (String) -> Void) -> Bool {
        guard let slug = slug(from: url, catalog: catalog) else { return false }
        openSettings(settingsPage)
        start(slug)
        return true
    }
}
