import AppKit
import IronPetCore
import UserNotifications

extension Bundle {
    /// True when the process runs from a `.app`, the only place `UNUserNotificationCenter.current()` is safe to call.
    var isApp: Bool { bundleURL.pathExtension == "app" && bundleIdentifier != nil }
}

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onOpen: ((String) -> Void)?

    /// UNUserNotificationCenter traps when the process is not inside an app bundle (e.g. `swift run`, or the xctest tool, which
    /// has a bundle id but is no `.app`).
    private let center: UNUserNotificationCenter? = Bundle.main.isApp ? UNUserNotificationCenter.current() : nil

    func start() {
        guard let center else { return NSLog("ironpet: not running from an app bundle, notifications disabled") }
        center.delegate = self
        let allow = UNNotificationAction(identifier: "allow", title: "Allow", options: [])
        let deny = UNNotificationAction(identifier: "deny", title: "Deny", options: [.destructive])
        let done = UNNotificationAction(identifier: "done", title: "Done", options: [])
        let snooze = UNNotificationAction(identifier: "snooze", title: "Snooze 10 min", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "approval", actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: "automation", actions: [done, snooze], intentIdentifiers: []),
            UNNotificationCategory(identifier: "automation-plain", actions: [], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if !granted { NSLog("ironpet: notifications not authorized \(error?.localizedDescription ?? "")") }
        }
    }

    func announce(_ session: AgentSession) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(session.source.displayName): \(session.status.label)"
        content.subtitle = session.workspaceName
        content.body = session.status == .needsInput
            ? (session.detail ?? session.prompt ?? "")
            : (session.summary ?? session.prompt ?? "")
        content.sound = session.status == .done ? nil : .default
        content.userInfo = ["session": session.id]
        let request = UNNotificationRequest(identifier: "\(session.id):\(session.status.rawValue)", content: content, trigger: nil)
        center.add(request)
    }

    /// Gets the id of the pet the notification is about, nil for agent 1.
    var onOpenChat: ((String?) -> Void)?
    var onApprovalAction: ((UUID, Bool) -> Void)?

    /// Approval request with Allow / Deny buttons, so the user can answer without switching apps.
    func announceApproval(id: UUID, title: String, detail: String, agent: String? = nil) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(Config.load().config.pet.name): \(title)"
        content.body = String(detail.prefix(240))
        content.sound = .default
        content.categoryIdentifier = "approval"
        content.userInfo = Self.approvalInfo(id: id, agent: agent)
        center.add(UNNotificationRequest(identifier: "approval:\(id.uuidString)", content: content, trigger: nil))
    }

    /// CI, review and Sentry alerts. Clicking opens the PR or issue.
    func announceSignal(_ signal: Signal) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(signal.label): \(signal.title)"
        content.body = signal.subtitle
        content.sound = signal.mood == .done ? nil : .default
        if let url = signal.url { content.userInfo = ["url": url.absoluteString] }
        center.add(UNNotificationRequest(identifier: signal.id, content: content, trigger: nil))
    }

    var onAutomationAction: ((_ ids: [String], _ snooze: Bool) -> Void)?

    /// An automation's bubble as a notification. With Done and Snooze buttons when the bubble has them.
    func announceAutomation(_ notice: AutomationNotice) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        if let subtitle = notice.subtitle { content.subtitle = subtitle }
        content.body = notice.body ?? ""
        content.sound = .default
        content.categoryIdentifier = notice.buttons.contains { $0.title == "Done" } ? "automation" : "automation-plain"
        content.userInfo = ["automation": notice.automationIDs.joined(separator: ",")]
        center.removeDeliveredNotifications(withIdentifiers: [notice.id])
        center.add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
    }

    /// Clicking opens `summary.md`.
    func announceMeetingSummary(_ url: URL) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "Meeting summary ready"
        content.body = url.deletingLastPathComponent().lastPathComponent
        content.sound = .default
        content.userInfo = ["file": url.path]
        center.add(UNNotificationRequest(identifier: "meeting-summary:\(url.path)", content: content, trigger: nil))
    }

    func clearApproval(id: UUID) {
        center?.removeDeliveredNotifications(withIdentifiers: ["approval:\(id.uuidString)"])
    }

    /// `agent` is the pet's id, already nil for agent 1, so an old notification and agent 1's carry the same keys.
    func announceChat(_ title: String, agent: String? = nil) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = "Click to open the chat."
        content.sound = .default
        content.userInfo = Self.chatInfo(agent: agent)
        center.add(UNNotificationRequest(identifier: "chat:\(UUID().uuidString)", content: content, trigger: nil))
    }

    static func chatInfo(agent: String?) -> [String: Any] {
        var info: [String: Any] = ["chat": true]
        if let agent { info["agent"] = agent }
        return info
    }

    static func approvalInfo(id: UUID, agent: String?) -> [String: Any] {
        var info: [String: Any] = ["approval": id.uuidString]
        if let agent { info["agent"] = agent }
        return info
    }

    enum Route: Equatable {
        case approval(UUID, allow: Bool)
        case openChat(agent: String?)
        case automation(ids: [String], snooze: Bool)
        case file(String)
        case url(URL)
        case session(String)
    }

    /// Where a click on a notification goes. A missing, empty or non-string agent means agent 1.
    static func route(_ info: [AnyHashable: Any], action: String) -> Route? {
        let agent = Announcer.bubbleAgent(info["agent"] as? String)
        if let raw = info["approval"] as? String, let id = UUID(uuidString: raw) {
            switch action {
            case "allow": return .approval(id, allow: true)
            case "deny": return .approval(id, allow: false)
            default: return .openChat(agent: agent)
            }
        } else if let raw = info["automation"] as? String {
            return .automation(ids: raw.split(separator: ",").map(String.init), snooze: action == "snooze")
        } else if let path = info["file"] as? String {
            return .file(path)
        } else if let link = info["url"] as? String, let url = URL(string: link) {
            return .url(url)
        } else if let id = info["session"] as? String {
            return .session(id)
        } else if info["chat"] != nil {
            return .openChat(agent: agent)
        }
        return nil
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let route = Self.route(response.notification.request.content.userInfo, action: response.actionIdentifier)
        DispatchQueue.main.async {
            switch route {
            case .approval(let id, let allow): self.onApprovalAction?(id, allow)
            case .openChat(let agent): self.onOpenChat?(agent)
            case .automation(let ids, let snooze): self.onAutomationAction?(ids, snooze)
            case .file(let path): NSWorkspace.shared.open(URL(fileURLWithPath: path))
            case .url(let url): NSWorkspace.shared.open(url)
            case .session(let id): self.onOpen?(id)
            case nil: break
            }
        }
        completionHandler()
    }
}
