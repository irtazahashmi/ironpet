# Desktop app UI parity with the Mac app

The Mac app is the reference. Every image comes from the apps' own preview renderers (`--render-previews`) over sample data, so nothing reads a real `~/.ironpet`. The Rust sample data matches the Mac sample (9 tasks, 4 automations, the login-test chat). Images are scaled to 520 px. The Mac images are dark. Full-size images, with the Mac's light captures, are in `/Users/Shared/ironpet-901-906-parity/` with an `index.md`.

Tickets: #900 (restyle), #901 to #906 (this work, all done in one PR except the items under "Remaining differences").

## Views

| View | Issue | Mac | Rust before | Rust after, dark | Rust after, light | What changed |
|---|---|---|---|---|---|---|
| Chat, finished | #901 | ![](desktop-ui-parity/mac/chat.jpg) | ![](desktop-ui-parity/rust-before/chat.png) | ![](desktop-ui-parity/rust-after/chat.png) | ![](desktop-ui-parity/rust-after/chat-light.png) | Header with the pet and name, avatars, an HH:MM clock under each message, tool calls folded into one row with a status icon, markdown and code, a send button. |
| Chat, working with an approval card | #901 | ![](desktop-ui-parity/mac/chat-approval.jpg) | ![](desktop-ui-parity/rust-before/chat-approval.png) | ![](desktop-ui-parity/rust-after/chat-approval.png) | ![](desktop-ui-parity/rust-after/chat-approval-light.png) | Approval card with Allow and Deny. The Mac capture is its approval state. |
| Chat, tool row open | #901 | none | none | ![](desktop-ui-parity/rust-after/chat-tools-open.png) | ![](desktop-ui-parity/rust-after/chat-tools-open-light.png) | A folded tool row opened to show the host's text for each call. |
| Chat, empty | #901 | none | ![](desktop-ui-parity/rust-before/chat-empty.png) | ![](desktop-ui-parity/rust-after/chat-empty.png) | ![](desktop-ui-parity/rust-after/chat-empty-light.png) | The Mac preview has no empty chat. |
| Inbox, by source | #903 | ![](desktop-ui-parity/mac/inbox.jpg) | ![](desktop-ui-parity/rust-before/inbox.png) | ![](desktop-ui-parity/rust-after/inbox.png) | ![](desktop-ui-parity/rust-after/inbox-light.png) | Source groups in the Mac's order, circle checkbox, label chips, due date, relative age, Open button, Group by and Labels menus, search, Add task. |
| Inbox, by date | #903 | ![](desktop-ui-parity/mac/inbox-date.jpg) | none | ![](desktop-ui-parity/rust-after/inbox-date.png) | ![](desktop-ui-parity/rust-after/inbox-date-light.png) | Today, Yesterday, This week and Earlier. |
| Inbox, edit form | #903 | ![](desktop-ui-parity/mac/inbox-edit.jpg) | none | ![](desktop-ui-parity/rust-after/inbox-edit.png) | ![](desktop-ui-parity/rust-after/inbox-edit-light.png) | Title, notes, due date and labels, with Save, Cancel and Delete. |
| Automations | #904 | ![](desktop-ui-parity/mac/automations.jpg) | ![](desktop-ui-parity/rust-before/automations.png) | ![](desktop-ui-parity/rust-after/automations.png) | ![](desktop-ui-parity/rust-after/automations-light.png) | A switch on each row, the schedule, the next run as a relative time, the computer, a search field, a ... menu with Run now and Show details, and Show logs. |
| Automations, detail with log | #904 | ![](desktop-ui-parity/mac/automation-detail.jpg) | none | ![](desktop-ui-parity/rust-after/automation-detail.png) | ![](desktop-ui-parity/rust-after/automation-detail-light.png) | The detail view lists the latest runs from the host's log. |
| Settings, General | #905 | ![](desktop-ui-parity/mac/settings-general.jpg) | ![](desktop-ui-parity/rust-before/settings-general.png) | ![](desktop-ui-parity/rust-after/settings-general.png) | ![](desktop-ui-parity/rust-after/settings-general-light.png) | Tabs. General holds appearance, the global hotkey and the pet. |
| Settings, Agent tab | #905 | none | none | ![](desktop-ui-parity/rust-after/settings-agent.png) | ![](desktop-ui-parity/rust-after/settings-agent-light.png) | The Mac has no such tab. |
| Settings, Devices tab | #905 | ![](desktop-ui-parity/mac/settings-devices.jpg) | none | ![](desktop-ui-parity/rust-after/settings-devices.png) | ![](desktop-ui-parity/rust-after/settings-devices-light.png) | The paired host and Unpair. The Mac tab is about pairing phones, so the two differ. |
| Onboarding, welcome | #905 | ![](desktop-ui-parity/mac/onboarding-welcome.jpg) | none | ![](desktop-ui-parity/rust-after/onboarding-welcome.png) | ![](desktop-ui-parity/rust-after/onboarding-welcome-light.png) | New step. |
| Onboarding, agent | #905 | ![](desktop-ui-parity/mac/onboarding-agent.jpg) | ![](desktop-ui-parity/rust-before/onboarding-agent.png) | ![](desktop-ui-parity/rust-after/onboarding-agent.png) | ![](desktop-ui-parity/rust-after/onboarding-agent-light.png) | Progress bar, pet bubble, Detected badges, radio, Not installed group. |
| Onboarding, sign in | #905 | ![](desktop-ui-parity/mac/onboarding-sign-in.jpg) | ![](desktop-ui-parity/rust-before/onboarding-sign-in.png) | ![](desktop-ui-parity/rust-after/onboarding-sign-in.png) | ![](desktop-ui-parity/rust-after/onboarding-sign-in-light.png) | The sign-in steps for the chosen agent. The Mac step is a login screen. |
| Onboarding, pet | #905 | ![](desktop-ui-parity/mac/onboarding-pet.jpg) | ![](desktop-ui-parity/rust-before/onboarding-pet.png) | ![](desktop-ui-parity/rust-after/onboarding-pet.png) | ![](desktop-ui-parity/rust-after/onboarding-pet-light.png) | Radio list. |
| Onboarding, ready | #905 | ![](desktop-ui-parity/mac/onboarding-ready.jpg) | none | ![](desktop-ui-parity/rust-after/onboarding-ready.png) | ![](desktop-ui-parity/rust-after/onboarding-ready-light.png) | New step. |
| Alerts | #902 | ![](desktop-ui-parity/mac/alerts.jpg) | none | ![](desktop-ui-parity/rust-after/alerts.png) | ![](desktop-ui-parity/rust-after/alerts-light.png) | Read-only list with Dismiss. |
| Agents | #902 | ![](desktop-ui-parity/mac/agents.jpg) | none | ![](desktop-ui-parity/rust-after/agents.png) | ![](desktop-ui-parity/rust-after/agents-light.png) | Sessions that need you come first. |
| Today | #902 | ![](desktop-ui-parity/mac/today.jpg) | none | ![](desktop-ui-parity/rust-after/today.png) | ![](desktop-ui-parity/rust-after/today-light.png) | The brief's lines and sections. |
| Memory | #902 | ![](desktop-ui-parity/mac/memory.jpg) | none | ![](desktop-ui-parity/rust-after/memory.png) | ![](desktop-ui-parity/rust-after/memory-light.png) | Pages with type, fact count and summary. |
| Transcripts | #902 | ![](desktop-ui-parity/mac/transcripts.jpg) | none | ![](desktop-ui-parity/rust-after/transcripts.png) | ![](desktop-ui-parity/rust-after/transcripts-light.png) | Meetings. Transcript opens the text below the list. |
| Notifications | #906 | ![](desktop-ui-parity/mac/notifications.jpg) | ![](desktop-ui-parity/rust-before/notifications.png) | ![](desktop-ui-parity/rust-after/notifications.png) | ![](desktop-ui-parity/rust-after/notifications-light.png) | Not changed. Light capture added. |

## What was built

- #906 Light theme. `ui.rs` has one `Palette` with a dark and a light set. `ThemeChoice` (System, Light, Dark) is saved in `desktop-settings.json` and set in Settings, General. System follows the window appearance. A test checks 4.5:1 contrast of text, muted text, status colours and chips on every background in both sets.
- #901 Chat. Logic is in `shell-core/src/transcript.rs`: folding tool calls into "Ran 1 command, read 1 file", the clock, and markdown (paragraphs, headings, bullets, fenced code, bold, italic, inline code). Allow and Deny post to `/v1/chat/approvals/:id`. The `chrono` crate (clock feature) gives the local time zone.
- #903 Inbox. Logic is in `shell-core/src/inbox.rs`: grouping by source or date, the labels filter, search, relative times, the Open address. The edit form posts to `/v1/suggestions/:id/edit`. The host already sent `created`, `sources` and `url`, so no host change was needed.
- #904 Automations. Switch, relative next run, the host's name as the device, search, Run now, and a detail view with the host's log (`/v1/automations/:id/log`, `/run-now`).
- #905 Settings has General, Agent and Devices tabs. Onboarding is Welcome, Agent, Sign in, Pet and Ready, with a progress line.
- #902 Alerts, Agents, Today, Memory and Transcripts are read-only lists over existing GET routes (`shell-core/src/browse.rs`).

Unit tests cover the theme choice and contrast, grouping, filters, search, relative times, the edit form, tool folding, the clock, markdown, approvals, automation search and next-run text, the onboarding step order, the settings tabs, the nav items and every read-only row builder. `cargo build`, `cargo test --workspace --locked` and `cargo clippy --workspace --features previews --locked -- -D warnings` pass in `desktop/`.

## Remaining differences (draft for one follow-up issue)

Not built in this PR, with the reason.

| Area | Item | Reason |
|---|---|---|
| Chat | Attach button | Needs a file dialog and `POST /v1/uploads`. |
| Chat | Settings popover in the header | The header button opens the Settings screen instead. |
| Inbox | Mac-only details such as notes in runs and mention links | The host sends `title_runs` and `notes_runs`. Not read yet. |
| Automations | New automation | Needs a definition editor. The issue calls it a feature. |
| Automations | Open automations.json | The file is on the host. |
| Automations | Delete, edit schedule, approve and reject in the actions menu | Only Run now and details are wired. |
| Onboarding | About you, Apps, Screen, Voice steps | Need host settings routes the desktop does not read, or macOS features (screen permission, Whisper). |
| Settings | Memory, Inbox, Prompts, Writing, Connections, Integrations, Voice, Meetings, Usage, Screen tabs | The same: host settings routes or macOS features. |
| Views | Timeline | The Mac's journal has no host route (docs/protocol.md, "journal"). Smallest option: read-only `GET /v1/journal/days` and `GET /v1/journal/:day`. |
| Views | Dashboards, Screen captures, Voice | Web, image and audio rendering. Waiting for a decision. |
| Views | Memory page detail, agent actions (acknowledge, ask), alert Ask, Today targets that open other views | Read-only lists only. |
| Theme | The pet, tray menu and notification previews use their own colours | The operating system draws the tray menu and toasts. |

## Not captured

- The Mac has no empty-chat, tool-row-open, or tray menu capture (an `NSMenu` does not render offscreen). The Mac has no popover captures.
- The Mac has no preview for the Rust-only Agent settings tab and the Welcome step looks different on the Mac.
