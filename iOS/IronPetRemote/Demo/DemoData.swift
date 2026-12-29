import Foundation
import IronPetKit

/// The sample Mac's content: an invented developer, their projects and a morning of work. Nothing here comes from a real person or
/// account, and no item carries a web address, so nothing in the demo opens a page. Times are relative to `now`, so the demo always
/// reads as today.
enum DemoData {
    static let petName = "Ghost"
    static let tricks = ["Wave", "Jump", "Dance", "Zoomies"]

    static func pet(mood: String, badge: Int, background: String) -> RemotePet {
        RemotePet(name: petName, mood: mood, badge: badge, tricks: tricks, background: background)
    }

    // MARK: Inbox

    /// `yyyy-MM-dd` for a day relative to `now`, in the phone's time zone.
    private static func day(_ offset: Int, from now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Calendar.current.date(byAdding: .day, value: offset, to: now) ?? now)
    }

    static func suggestions(now: Date) -> [RemoteSuggestion] {
        [
            RemoteSuggestion(id: "demo-in-1", title: "Send Maya the release notes draft", created: now.addingTimeInterval(-25 * 60), origin: "meeting",
                             originDetail: "Release sync", due: day(0, from: now), notes: "She wants them before the 3 pm review.",
                             sources: [RemoteSource(kind: "meeting", ref: "Release sync", label: "Release sync")]),
            RemoteSuggestion(id: "demo-in-2", title: "Look at the flaky checkout test", created: now.addingTimeInterval(-50 * 60), origin: "automation",
                             originDetail: "CI watcher", due: day(-1, from: now), notes: "Failed 3 of the last 10 runs on main.",
                             sources: [RemoteSource(kind: "automation", ref: "CI watcher", label: "CI watcher")], labels: ["work"]),
            RemoteSuggestion(id: "demo-in-3", title: "Review PR #317: Cache the pricing table", created: now.addingTimeInterval(-80 * 60), origin: "automation",
                             originDetail: "GitHub", sources: [RemoteSource(kind: "pr", ref: "lighthouse#317", label: "lighthouse#317")]),
            RemoteSuggestion(id: "demo-in-4", title: "Book a room for Thursday's design review", created: now.addingTimeInterval(-3 * 3600), origin: "automation",
                             due: day(1, from: now), sources: [RemoteSource(kind: "chat", ref: "Planning", label: "Planning")]),
            RemoteSuggestion(id: "demo-in-6", title: "Reply to Sam about the Q4 budget", created: now.addingTimeInterval(-6 * 60), origin: "automation",
                             originDetail: "Mail watcher", due: day(0, from: now), notes: "Sam asks for the final number before the planning call.",
                             url: "https://mail.example.com/thread/q4-budget", sourceRef: .object(["reason": .string("Email from Sam")]),
                             sources: [RemoteSource(kind: "email", ref: "thread-q4", url: "https://mail.example.com/thread/q4-budget", label: "Email from Sam"),
                                       RemoteSource(kind: "chat", ref: "Planning", label: "Planning")], labels: ["work"]),
            RemoteSuggestion(id: "demo-in-5", title: "Renew the staging certificate", created: now.addingTimeInterval(-5 * 3600), origin: "automation",
                             due: day(9, from: now), notes: "Expires in 9 days.", sources: [RemoteSource(kind: "agent", ref: "Ghost", label: "Ghost")]),
        ]
    }

    // MARK: Pet

    static func bubbles(now: Date) -> [RemoteBubble] {
        [
            RemoteBubble(id: "demo-bubble-done", symbol: "checkmark.circle.fill", title: "lighthouse: Done", body: "Claude Code edited 4 files and the tests pass.",
                         actions: [RemoteBubbleAction(id: "open", title: "Seen", style: "primary"), RemoteBubbleAction(id: "snooze", title: "Snooze")]),
            RemoteBubble(id: "demo-bubble-approval", symbol: "hand.raised.fill", title: "Claude Code wants to run npm test", body: "In lighthouse", macOnly: true),
        ]
    }

    // MARK: Agents

    static func agents(now: Date) -> [RemoteAgent] {
        [
            RemoteAgent(id: "demo-s-needs", status: .needsInput, statusLabel: "Needs input", workspace: "lighthouse",
                        prompt: "Fix the flaky checkout test", detail: "Allow npm test -- checkout?", summary: "Found a race in the cart fixture",
                        editedFiles: ["src/cart/fixture.ts"], updated: now.addingTimeInterval(-2 * 60),
                        lastResponse: "The test reads the cart before the fixture finishes writing it. I made the fixture await the write. Can I run the checkout tests to confirm?"),
            RemoteAgent(id: "demo-s-run", source: "codex", sourceName: "Codex", status: .running, statusLabel: "Running", workspace: "api",
                        prompt: "Add pagination to GET /orders", summary: "Writing the cursor encoder", editedFiles: ["routes/orders.ts", "lib/cursor.ts"],
                        updated: now.addingTimeInterval(-40)),
            RemoteAgent(id: "demo-s-done", source: "cursor", sourceName: "Cursor", status: .done, statusLabel: "Done", workspace: "docs",
                        prompt: "Update the setup guide for the new installer", summary: "Edited 2 files",
                        editedFiles: ["guides/setup.md", "guides/troubleshooting.md"], updated: now.addingTimeInterval(-18 * 60),
                        lastResponse: "The setup guide now uses the new installer, and the troubleshooting page covers the Keychain prompt."),
            RemoteAgent(id: "demo-s-failed", source: "gemini", sourceName: "Gemini CLI", status: .failed, statusLabel: "Failed", workspace: "infra",
                        prompt: "Bump the Terraform provider", summary: "terraform plan failed: provider needs a newer CLI",
                        updated: now.addingTimeInterval(-55 * 60), lastResponse: "terraform plan stopped because the provider needs Terraform 1.9 or newer."),
        ]
    }

    // MARK: Alerts

    static func alerts(now: Date) -> [RemoteAlert] {
        [
            RemoteAlert(id: "demo-al-ci", title: "CI failed on main", subtitle: "lighthouse · build #482", label: "CI failed", symbol: "xmark.octagon.fill",
                        mood: "failed", date: now.addingTimeInterval(-12 * 60), detail: "checkout.spec.ts timed out after 30 s."),
            RemoteAlert(id: "demo-al-pr", title: "Review requested on #317", subtitle: "Cache the pricing table", label: "Review", symbol: "arrow.triangle.pull",
                        date: now.addingTimeInterval(-80 * 60)),
            RemoteAlert(id: "demo-al-sentry", title: "TypeError: price is undefined", subtitle: "web · 38 events in the last hour", label: "Sentry",
                        symbol: "ladybug.fill", mood: "failed", date: now.addingTimeInterval(-30 * 60)),
        ]
    }

    // MARK: Today

    static func brief(agents: [RemoteAgent], alerts: [RemoteAlert]) -> RemoteToday {
        let waiting = agents.filter { $0.status == .needsInput }
        var sections: [TodaySection] = []
        sections.append(TodaySection(id: "agents", title: "Agents", items: waiting.map {
            TodayItem(id: "today-\($0.id)", symbol: "terminal", title: "\($0.workspace) needs you", subtitle: $0.detail, target: TodayTarget(type: .session, id: $0.id))
        }))
        sections.append(TodaySection(id: "alerts", title: "Alerts", items: alerts.map {
            TodayItem(id: "today-\($0.id)", symbol: "exclamationmark.triangle", title: $0.title, subtitle: $0.subtitle, target: TodayTarget(type: .alert, id: $0.id))
        }))
        sections.append(TodaySection(id: "meetings", title: "Meetings", items: [
            TodayItem(id: "today-meeting", symbol: SharedSymbols.meetings, title: "Release sync", subtitle: "Summary ready", target: TodayTarget(type: .meeting, id: "demo-m-release")),
        ]))
        let lines = ["\(waiting.count) agent\(waiting.count == 1 ? "" : "s") need\(waiting.count == 1 ? "s" : "") you", "\(alerts.count) open alerts"]
        return RemoteToday(kind: "brief", title: "Morning brief", lines: lines, sections: sections)
    }

    static func recap(agents: [RemoteAgent]) -> RemoteToday {
        let finished = agents.filter { $0.status == .done || $0.status == .failed }
        return RemoteToday(kind: "recap", title: "Today's recap", sections: [
            TodaySection(id: "finished", title: "Finished", items: finished.map {
                TodayItem(id: "recap-\($0.id)", symbol: $0.status == .done ? "checkmark.circle" : "xmark.circle", title: "\($0.workspace): \($0.statusLabel)",
                          subtitle: $0.summary, target: TodayTarget(type: .session, id: $0.id))
            }),
            TodaySection(id: "meetings", title: "Meetings", items: [
                TodayItem(id: "recap-meeting", symbol: SharedSymbols.meetings, title: "Release sync", subtitle: "3 follow-ups added to the Inbox",
                          target: TodayTarget(type: .meeting, id: "demo-m-release")),
            ]),
        ])
    }

    // MARK: Chat

    static let agent = RemoteChatAgent(id: "claude", name: "Claude Code")

    static let chatOptions = RemoteChatOptions(
        agents: [.init(id: "claude", name: "Claude Code"), .init(id: "codex", name: "Codex"), .init(id: "cursor", name: "Cursor")],
        models: [.init(id: "sonnet", name: "Sonnet"), .init(id: "opus", name: "Opus")],
        folders: [.init(id: "/Users/demo/code/lighthouse", name: "lighthouse"), .init(id: "/Users/demo/code/api", name: "api")],
        folder: "/Users/demo/code/lighthouse",
        modes: [.init(id: "default", name: "Ask", detail: "Asks before edits and commands"), .init(id: "acceptEdits", name: "Accept edits", detail: "Edits files, asks before commands")],
        mode: "default")

    static func chat(now: Date) -> RemoteChatSnapshot {
        func at(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        let items = [
            RemoteChatItem(id: "demo-c-1", kind: "user", date: at(14), origin: "ios", text: "Why is the checkout test flaky on CI?"),
            RemoteChatItem(id: "demo-c-2", kind: "tool", date: at(13.8), text: "Read src/cart/fixture.ts", ok: true),
            RemoteChatItem(id: "demo-c-3", kind: "tool", date: at(13.6), text: "Searched for \"seedCart\"", ok: true),
            RemoteChatItem(id: "demo-c-4", kind: "assistant", date: at(13), text: """
                It is a race in the cart fixture. `seedCart()` starts the write but does not wait for it, so on a busy CI machine the test \
                sometimes reads an empty cart.

                **The fix:**

                ```ts
                export async function seedCart(page: Page, items: Item[]) {
                  await page.evaluate((items) => window.cart.replace(items), items)
                  await page.waitForFunction(() => window.cart.ready)
                }
                ```

                - Awaits the write before the test continues
                - Waits for `cart.ready`, which the app sets after it renders
                """),
            RemoteChatItem(id: "demo-c-4w", kind: "assistant", date: at(12), text: "Test runners compared: Playwright, Cypress, Vitest.", widget: comparisonWidget(sortedBySpeed: false, revision: 0)),
            RemoteChatItem(id: "demo-c-5", kind: "user", date: at(4), origin: "ios", text: "Nice. Apply it and run the checkout tests."),
            RemoteChatItem(id: "demo-c-6", kind: "tool", date: at(3.5), text: "Edited src/cart/fixture.ts", ok: true),
            RemoteChatItem(id: "demo-c-7", kind: "assistant", date: at(3), text: "Done. I need your OK to run `npm test -- checkout`."),
        ]
        return RemoteChatSnapshot(threadID: "demo-th-now", title: "Flaky checkout test", state: "running", running: true, activity: "Waiting for approval",
                                  folderLabel: "lighthouse", agent: agent, model: "Sonnet", runStarted: at(4), items: items,
                                  approvals: [RemoteApproval(id: "demo-approval-1", title: "Run npm test -- checkout", detail: "In lighthouse")],
                                  background: [RemoteBackgroundItem(id: "demo-job-1", kind: "job", title: "Nightly dependency audit", state: "done", steps: 6,
                                                                    startedAt: at(90), endedAt: at(84), result: "No vulnerable packages")],
                                  options: chatOptions)
    }

    /// The sample widget reply: a comparison table with a toggle that sorts it. The demo Mac answers the toggle with the sorted table.
    static func comparisonWidget(sortedBySpeed: Bool, revision: Int) -> RemoteChatWidget {
        var rows = [["Playwright", "4.2 s", "Chromium, Firefox, WebKit"], ["Cypress", "6.8 s", "Chromium, Firefox"], ["Vitest", "1.3 s", "jsdom"]]
        if sortedBySpeed { rows.sort { $0[1].dropLast(2).compare($1[1].dropLast(2), options: .numeric) == .orderedAscending } }
        let tree = DashboardNode(type: "column", children: [
            DashboardNode(type: "toggle", label: "Fastest first", value: sortedBySpeed ? "true" : "false", action: "sort"),
            DashboardNode(type: "table", columns: ["Runner", "Checkout suite", "Browsers"], rows: rows),
        ])
        return RemoteChatWidget(tree: tree, title: "Test runners compared", revision: revision)
    }

    static func threads(now: Date) -> [RemoteChatThread] {
        [
            RemoteChatThread(id: "demo-th-orders", title: "Pagination for /orders", folderLabel: "api", updated: now.addingTimeInterval(-2 * 3600)),
            RemoteChatThread(id: "demo-th-notes", title: "Release notes for 2.4", folderLabel: "lighthouse", updated: now.addingTimeInterval(-26 * 3600)),
            RemoteChatThread(id: "demo-th-plan", title: "Plan the week", folderLabel: "", updated: now.addingTimeInterval(-3 * 86400)),
        ]
    }

    static func threadItems(_ id: String, now: Date) -> [RemoteChatItem] {
        let date = now.addingTimeInterval(-2 * 3600)
        switch id {
        case "demo-th-orders":
            return [RemoteChatItem(id: "\(id)-1", kind: "user", date: date, text: "How should /orders page?"),
                    RemoteChatItem(id: "\(id)-2", kind: "assistant", date: date, text: "Use an opaque cursor of `(created_at, id)` so new orders never shift a page.")]
        case "demo-th-notes":
            return [RemoteChatItem(id: "\(id)-1", kind: "user", date: date, text: "Draft the 2.4 release notes from the merged PRs."),
                    RemoteChatItem(id: "\(id)-2", kind: "assistant", date: date, text: "## 2.4\n- Faster pricing page (cached table)\n- Checkout no longer drops items on slow networks\n- New dark theme for receipts")]
        default:
            return [RemoteChatItem(id: "\(id)-1", kind: "user", date: date, text: "What is on this week?"),
                    RemoteChatItem(id: "\(id)-2", kind: "assistant", date: date, text: "Release on Thursday, design review Wednesday, and the staging certificate to renew.")]
        }
    }

    /// The answers the sample agent gives, in turn, to messages typed in the demo.
    static let replies = [
        "This is the demo, so I am not connected to a real Mac. With IronPet on your Mac, your message goes to the agent that is open there and its answer streams back here.",
        "Sure. In a paired app I would pass that to Claude Code on your Mac, and you could approve any command it wants to run from this screen.",
        "Got it. Try the Inbox, Agents and More tabs too: everything there is sample data you can tap through.",
    ]

    static let voiceTranscript = "What needs me this morning?"

    static func agentRecords() -> [RemoteAgentRecord] { [RemoteAgentRecord(id: defaultAgentID, number: 1, name: petName)] }

    // MARK: Automations

    static func automations(now: Date) -> [RemoteAutomation] {
        [
            RemoteAutomation(id: "demo-water", name: "Drink water", trigger: "every 45 minutes", triggerType: "interval", action: "bubble",
                             nextRun: now.addingTimeInterval(20 * 60), lastRun: RemoteAutomationRun(date: now.addingTimeInterval(-25 * 60), outcome: "ok", output: "Bubble shown")),
            RemoteAutomation(id: "demo-brief", name: "Morning brief", trigger: "daily at 09:00", triggerType: "daily", action: "digest",
                             nextRun: now.addingTimeInterval(20 * 3600), lastRun: RemoteAutomationRun(date: now.addingTimeInterval(-3 * 3600), outcome: "ok", output: "Brief sent to the pet")),
            RemoteAutomation(id: "demo-ci", name: "CI watcher", trigger: "polls every 5 minutes", triggerType: "poll", action: "shell", createdBy: "agent:ghost",
                             approval: "pending", approvalDetail: "gh run list --branch main --limit 5"),
            RemoteAutomation(id: "demo-prs", name: "PRs waiting on me", enabled: false, trigger: "weekdays at 14:00", triggerType: "daily", action: "prompt",
                             lastRun: RemoteAutomationRun(date: now.addingTimeInterval(-26 * 3600), outcome: "ok", output: "2 reviews waiting")),
        ]
    }

    static func automationHistory(now: Date) -> [RemoteAutomationRun] {
        (1...4).map { RemoteAutomationRun(date: now.addingTimeInterval(-Double($0) * 45 * 60), outcome: "ok", output: "Bubble shown") }
    }

    static func automationLog(_ id: String, now: Date) -> [RemoteAutomationLogEntry] {
        (1...4).map { RemoteAutomationLogEntry(id: $0, automation: id, date: now.addingTimeInterval(-Double($0) * 45 * 60), duration: 0.2, outcome: "ok", summary: "Ran on schedule") }
    }

    // MARK: Meetings

    static func meetings(now: Date) -> [RemoteMeeting] {
        [
            RemoteMeeting(id: "demo-m-release", date: now.addingTimeInterval(-2 * 3600), preview: "Ship 2.4 on Thursday; checkout fix is the last blocker.",
                          hasSummary: true, hasTranscript: true, hasAudio: true, title: "Release sync"),
            RemoteMeeting(id: "demo-m-design", date: now.addingTimeInterval(-26 * 3600), preview: "Receipts get the dark theme; icons stay as they are.",
                          hasSummary: true, hasTranscript: true, title: "Design review"),
            RemoteMeeting(id: "demo-m-1on1", date: now.addingTimeInterval(-3 * 86400), preview: "Talked about the on-call rotation.", hasTranscript: true, title: "1:1 with Maya"),
        ]
    }

    static func summaries() -> [String: String] {
        [
            "demo-m-release": """
                ## Summary
                The team agreed to ship 2.4 on Thursday. The flaky checkout test is the last blocker.

                ## Decisions
                - Release on Thursday after the 3 pm review
                - Pricing cache goes in behind a flag

                ## Follow-ups
                - Send Maya the release notes draft
                - Fix the flaky checkout test
                - Renew the staging certificate
                """,
            "demo-m-design": "## Summary\nReceipts get the dark theme. The icon set stays as it is until after the release.\n\n## Follow-ups\n- Book a room for Thursday's design review",
        ]
    }

    static func transcripts() -> [String: String] {
        [
            "demo-m-release": "# Release sync\n[10:00:04] Maya: Where are we with 2.4?\n[10:00:11] Me: Everything is in except the checkout fix.\n[10:00:19] Maya: Then let's ship Thursday if CI is green.\n[10:00:30] Me: I'll send you the notes draft today.",
            "demo-m-design": "# Design review\n[15:00:02] Ana: Dark receipts look good.\n[15:00:15] Me: Agreed, and the icons can wait.",
            "demo-m-1on1": "# 1:1 with Maya\n[09:30:00] Maya: How is on-call going?\n[09:30:08] Me: Quiet week, two pages, both CI.",
        ]
    }

    // MARK: Memory

    static func memoryPages(now: Date) -> [RemoteMemoryPage] {
        let day = now.addingTimeInterval(-86400)
        let today = now.formatted(.iso8601.year().month().day())
        func link(_ id: String, _ name: String, _ type: String, _ label: String, _ mentions: Int) -> RemoteMemoryLink {
            RemoteMemoryLink(id: id, name: name, type: type, typeLabel: label, mentions: mentions, lastSeen: day)
        }
        return [
            RemoteMemoryPage(id: "page_demo01", type: "project", typeLabel: "Project", title: "Lighthouse", aliases: ["lighthouse", "LH"],
                             identifiers: ["git.example/lighthouse"],
                             facts: [RemoteMemoryFact(id: "claim_demo1", text: "Releases go out on Thursdays after the 3 pm review.", date: today, pinned: true, sources: ["meeting"]),
                                     RemoteMemoryFact(id: "claim_demo2", text: "Checkout tests run with Playwright on CI.", date: today, pinned: false, sources: ["chat:demo"])],
                             linkGroups: [RemoteMemoryLinkGroup(title: "Worked on by", links: [link("page_demo02", "Maya Chen", "person", "Person", 24)]),
                                          RemoteMemoryLinkGroup(title: "Uses", links: [link("page_demo03", "Linear", "tool", "Tool", 9)])],
                             updated: now, firstSeen: day),
            RemoteMemoryPage(id: "page_demo02", type: "person", typeLabel: "Person", title: "Maya Chen", aliases: ["Maya"],
                             facts: [RemoteMemoryFact(id: "claim_demo3", text: "Leads the Lighthouse release and reviews every release build.", date: today, pinned: false, sources: ["meeting"])],
                             linkGroups: [RemoteMemoryLinkGroup(title: "Works on", links: [link("page_demo01", "Lighthouse", "project", "Project", 24)])],
                             updated: now, firstSeen: day),
            RemoteMemoryPage(id: "page_demo03", type: "tool", typeLabel: "Tool", title: "Linear",
                             facts: [RemoteMemoryFact(id: "claim_demo4", text: "The team tracks bugs in the LH project.", date: today, pinned: false, sources: ["tasks"])],
                             updated: day, firstSeen: day),
        ]
    }

    // MARK: Screen

    static func screenWindows(now: Date) -> [RemoteScreenWindow] {
        func at(_ minutes: Double) -> String { DateFormatter.demo.string(from: now.addingTimeInterval(-minutes * 60)) }
        return [
            RemoteScreenWindow(app: "Slack", window: "Maya (DM)", container: "Maya",
                               changes: ["\(at(8)) message | Can you send the notes before 3? | c101 #a1", "\(at(6)) message | Sure, drafting them now | c102 #a2"]),
            RemoteScreenWindow(app: "Xcode", window: "lighthouse — fixture.ts", changes: ["\(at(20)) edit | seedCart awaits the write | c103"]),
            RemoteScreenWindow(app: "Safari", window: "Playwright docs: waitForFunction", changes: ["\(at(30)) page | waitForFunction | c104"], more: 2),
        ]
    }

    static func screenCapture(_ id: Int, now: Date) -> RemoteScreenCapture? {
        switch id {
        case 101, 102:
            return RemoteScreenCapture(id: id, time: now.addingTimeInterval(-6 * 60), app: "Slack", window: "Maya (DM)", trigger: "click",
                                       outline: "Window\n  List (2)\n    Group: Can you send the notes before 3?\n    Group: Sure, drafting them now")
        case 103:
            return RemoteScreenCapture(id: id, time: now.addingTimeInterval(-20 * 60), app: "Xcode", window: "lighthouse — fixture.ts", trigger: "typing",
                                       outline: "Window\n  Editor\n    Text: export async function seedCart(page, items) {")
        case 104:
            return RemoteScreenCapture(id: id, time: now.addingTimeInterval(-30 * 60), app: "Safari", window: "Playwright docs: waitForFunction", trigger: "focus",
                                       outline: "Window\n  Web content\n    Heading: page.waitForFunction(pageFunction)")
        default: return nil
        }
    }

    // MARK: Settings

    static let config = RemoteConfig(pet: .init(name: petName), speech: .init(enabled: true, voice: "am_puck"), chat: .init(background: "ghosts"),
                                     screenCapture: .init(enabled: true), meetings: .init(enabled: true))

    static let pets = [RemotePetChoice(id: "demo-pet-ghost", name: "Ghost", builtIn: true, selected: true),
                       RemotePetChoice(id: "demo-pet-mochi", name: "Mochi", builtIn: true),
                       RemotePetChoice(id: "demo-pet-panda", name: "Panda", builtIn: true)]

    static let usage = RemoteUsage(days: 7, rows: [.init(feature: "chat", model: "claude-sonnet", requests: 148, totalTokens: 412_000, cost: 3.12),
                                                  .init(feature: "meetings", model: "whisper", requests: 21),
                                                  .init(feature: "voice", model: "kokoro", requests: 64)],
                                   todayCost: 0.48, rangeCost: 3.12, hasCost: true)

    // MARK: Dashboards

    static let dashboard = RemoteDashboard(id: "demo-dash-release", title: "Release 2.4", icon: "shippingbox", color: "indigo", showsCount: true, count: 1)

    /// A dashboard that asks for three capabilities, so the demo shows the approval card the Mac's sheet shows.
    static let pendingDashboard = RemoteDashboard(
        id: "demo-dash-focus", title: "Vault", icon: "lock.shield", color: "teal", approval: "pending",
        capabilities: [
            RemoteDashboardCapability(kind: "run", title: "Run commands", detail: "vault status, vault list, vault sync. Runs as you, without a shell."),
            RemoteDashboardCapability(kind: "terminal", title: "Open terminals", detail: "vault shell. Opens an interactive terminal that runs as you, without a shell."),
            RemoteDashboardCapability(kind: "prompt", title: "Prompt the pet", detail: "Buttons can send the pet a message. Each one shows in Chat as sent by the dashboard."),
        ],
        pendingTokens: ["prompt", "run:vault list", "run:vault status", "run:vault sync", "terminal:vault shell"], decided: false)

    /// A checklist row that opens on tap, swipes to Done and counts its taps in the caption. The UI test reads the count.
    private static func row(_ id: String, _ text: String, badge: String, symbol: String, taps: [String: Int], tooltip: DashboardNode? = nil) -> DashboardNode {
        DashboardNode(type: "item", text: text, caption: taps["row-\(id)"].map { "Opened \($0)" }, badge: badge, symbol: symbol,
                      action: "row-\(id)", actions: [done(id)], tooltip: tooltip)
    }

    private static func done(_ id: String) -> DashboardItemAction {
        DashboardItemAction(label: "Done", symbol: "checkmark.circle", action: "done-\(id)")
    }

    static func dashboardView(checked: Bool, detail: Bool = false, notesDone: Bool = false, taps: [String: Int] = [:], now: Date) -> RemoteDashboardView {
        // The checklist's detail state, like a class dashboard that says `canGoBack()`. The system back gesture leaves it for the list.
        if detail {
            let root = DashboardNode(type: "column", children: [DashboardNode(type: "text", text: "Release notes are a draft. Two sections are missing.")])
            return RemoteDashboardView(dashboard: dashboard, root: root, updated: now, canGoBack: true)
        }
        let root = DashboardNode(type: "column", children: [
            DashboardNode(type: "row", children: [
                DashboardNode(type: "stat", label: "Open PRs", value: "3", tone: "info"),
                DashboardNode(type: "stat", label: "CI", value: checked ? "Green" : "Red", tone: checked ? "good" : "bad"),
            ]),
            DashboardNode(type: "card", text: "Checklist", children: [
                DashboardNode(type: "list", children: [
                    row("notes", "Release notes", badge: notesDone ? "Done" : "Draft", symbol: "doc.text", taps: taps,
                        tooltip: DashboardNode(type: "text", text: "Two sections are missing.")),
                    row("checkout", "Checkout test", badge: checked ? "Fixed" : "Flaky", symbol: checked ? "checkmark.circle" : "exclamationmark.triangle", taps: taps),
                    row("certificate", "Staging certificate", badge: "9 days", symbol: "lock", taps: taps),
                ] + (1...8).map { row("extra\($0)", "Follow-up \($0)", badge: "Open", symbol: "circle", taps: taps) }),
            ]),
            DashboardNode(type: "button", label: "Open the checklist", tone: "info", symbol: "list.bullet", action: "detail", tooltip: DashboardNode(type: "text", text: "Shows the full checklist.")),
            DashboardNode(type: "button", label: "Ask Ghost for a status", symbol: "bubble.left", action: "ask"),
            DashboardNode(type: "terminal", height: 240, command: ["demo-agent"], approved: true),
        ])
        return RemoteDashboardView(dashboard: dashboard, root: root, updated: now)
    }
}

extension DateFormatter {
    /// The change-list time format, `2026-11-21T09:58+01:00`.
    static let demo: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mmxxx"
        return formatter
    }()
}
