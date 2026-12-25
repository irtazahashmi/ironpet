import AuthenticationServices
import Foundation
import IronPetKit
import Observation
import Security
import UIKit

/// The Composio credential in the phone's Keychain: readable after the first unlock, never moved by a backup or iCloud Keychain, and
/// sent to nobody but Composio.
// @unchecked Sendable: `service` is a constant and the Keychain serializes access.
final class KeychainComposioStore: ComposioCredentialStoring, @unchecked Sendable {
    private let service: String
    private let account = "credential"

    init(service: String = "dev.ironpet.remote.composio") { self.service = service }

    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    func load() -> ComposioCredential? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ComposioCredential.self, from: data)
    }

    @discardableResult
    func save(_ credential: ComposioCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        delete()
        var query = base
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func delete() { SecItemDelete(base as CFDictionary) }
}

/// The phone's Composio sign-in and connected apps, on the same `ComposioAccount` the Mac uses.
@MainActor @Observable
final class PhoneComposioModel {
    private(set) var state: ComposioAccount.State
    private(set) var apps: [ComposioApp] = []
    private(set) var error: String?
    private(set) var loadingApps = false

    @ObservationIgnored let account: ComposioAccount
    @ObservationIgnored private let presenter = WebAuthPresenter()
    static let callbackScheme = "ironpet-composio"

    init(store: any ComposioCredentialStoring = KeychainComposioStore(), transport: @escaping ComposioOAuth.Transport = PhoneComposioModel.urlSessionTransport) {
        account = ComposioAccount(store: store, transport: transport)
        state = account.state
        account.onChange = { [weak self] in self?.mirror() }
    }

    private func mirror() {
        state = account.state
        apps = account.apps
        error = account.error
        loadingApps = account.loadingApps
    }

    var isSignedIn: Bool { account.isSignedIn }

    var onboardingApps: OnboardingApps { OnboardingApps(state: state, apps: apps) }

    func signIn() async {
        let presenter = presenter
        await account.signIn(browser: .init(redirect: { "\(Self.callbackScheme)://callback" }, authorize: { url in
            try await presenter.authorize(url, scheme: Self.callbackScheme)
        }))
    }

    func saveAPIKey(_ key: String) { account.saveAPIKey(key); Task { await refreshApps() } }
    func signOut() { account.signOut() }
    func refreshApps() async { await account.refreshApps() }

    /// Opens Composio's page where the user approves the app. The list reloads when the person comes back to the app.
    func connect(_ slug: String) async {
        do {
            switch try await account.connect(slug) {
            case .connected: await account.refreshApps()
            case .link(let url): await UIApplication.shared.open(url)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// A client with a current token, for the agent's tools.
    func client() async throws -> ComposioMCPClient {
        guard await account.renewIfNeeded(), let client = account.client else { throw AgentError("Sign in to Composio first, in Settings.") }
        return client
    }

    static let urlSessionTransport: ComposioOAuth.Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Runs one Composio call for the agent.
struct PhoneComposioCalls: ComposioCalling {
    let model: PhoneComposioModel
    func call(_ tool: String, _ arguments: [String: Any]) async throws -> String {
        let client = try await model.client()
        return try await client.call(tool, arguments)
    }
}

/// Shows the browser sign-in in a system sheet.
@MainActor
final class WebAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow }) ?? ASPresentationAnchor()
        }
    }

    func authorize(_ url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                if let callback { continuation.resume(returning: callback) } else {
                    continuation.resume(throwing: error ?? ComposioOAuth.Failure(message: "The sign-in did not finish."))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() { continuation.resume(throwing: ComposioOAuth.Failure(message: "The sign-in could not open.")) }
        }
    }
}

/// Asks before an action that sends, posts, deletes or pays, unless the policy lets it run. The phone's chat shows `pending` as an approval card (`PhoneChatServer` hands it to the shared chat screen as a `RemoteApproval`) and answers it.
@MainActor @Observable
final class ComposioApprovalCenter: ComposioApprover, MacToolApprover {
    /// `runsOn` is the Mac that runs the tool, for a call to a Mac. The card shows it as "Runs on". `always` are the tools "Always allow" remembers.
    struct Request: Identifiable { let id = UUID(); let title: String; let detail: String; var runsOn: String?; var always: [PhoneAllowedTool] = [] }

    private(set) var pending: Request?
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored let policy: PhoneApprovalPolicy

    init(policy: PhoneApprovalPolicy) { self.policy = policy }

    nonisolated func approve(title: String, detail: String) async -> Bool {
        await ask(title: title, detail: detail, runsOn: nil, tools: [], runs: { _ in false })
    }

    nonisolated func approve(title: String, detail: String, slugs: [String]) async -> Bool {
        await ask(title: title, detail: detail, runsOn: nil, tools: slugs.map { PhoneAllowedTool(kind: .composio, name: $0) },
                  runs: { $0.runsWithoutCard(composio: slugs) })
    }

    nonisolated func approve(title: String, detail: String, runsOn: String) async -> Bool {
        await ask(title: title, detail: detail, runsOn: runsOn, tools: [], runs: { _ in false })
    }

    nonisolated func approve(title: String, detail: String, runsOn: String, tool: String) async -> Bool {
        await ask(title: title, detail: detail, runsOn: runsOn, tools: [PhoneAllowedTool(kind: .mac, name: tool)],
                  runs: { $0.runsWithoutCard(macTool: tool) })
    }

    private nonisolated func ask(title: String, detail: String, runsOn: String?, tools: [PhoneAllowedTool],
                                 runs: @escaping @MainActor @Sendable (PhoneApprovalPolicy) -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                if runs(self.policy) { continuation.resume(returning: true); return }
                // A second request while one is open is declined, so two cards never stack.
                guard self.continuation == nil else { continuation.resume(returning: false); return }
                self.continuation = continuation
                self.pending = Request(title: title, detail: detail, runsOn: runsOn, always: tools)
            }
        }
    }

    /// `always` also remembers the tools of the card, so the next call to each runs without one.
    func answer(_ allowed: Bool, always: Bool = false) {
        if allowed, always, let pending { policy.allow(pending.always) }
        pending = nil
        continuation?.resume(returning: allowed)
        continuation = nil
    }
}
