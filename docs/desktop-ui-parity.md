# Desktop app UI parity with the Mac app

The Mac app is the reference. Every image comes from the apps' own preview renderers (`--render-previews`) over sample data, so nothing reads a real `~/.ironpet`. The Rust sample data (9 tasks, 4 automations, the login-test chat) was changed to match the Mac sample, so counts and wording line up. Mac images are the dark theme. Images are scaled to 520 px. Ticket: #900.

## Views

| View | Mac | Rust before | Rust after | What changed |
|---|---|---|---|---|
| Chat, with tool rows | ![](desktop-ui-parity/mac/chat.png) | ![](desktop-ui-parity/rust-before/chat.png) | ![](desktop-ui-parity/rust-after/chat.png) | The person's messages are blue right-aligned bubbles, agent text has no name label, tool rows are small grey text, the composer is a pill. Differences left: #901. |
| Chat, streaming | ![](desktop-ui-parity/mac/chat-streaming.png) | ![](desktop-ui-parity/rust-before/chat-streaming.png) | ![](desktop-ui-parity/rust-after/chat-streaming.png) | Same restyle. The status line above the composer shows the running activity. The Mac capture is its running state with an approval card, the nearest Mac sample. Left: #901. |
| Chat, empty | none | ![](desktop-ui-parity/rust-before/chat-empty.png) | ![](desktop-ui-parity/rust-after/chat-empty.png) | The Mac preview renderer has no empty-chat state, and adding one would change `Sources/IronPet`, which is out of scope. Rust shows only the composer. |
| Inbox / Tasks | ![](desktop-ui-parity/mac/inbox.png) | ![](desktop-ui-parity/rust-before/inbox.png) | ![](desktop-ui-parity/rust-after/inbox.png) | Added a "Tasks, N open" heading and rounded card rows. The sample now holds the same 9 tasks. Left: #903. |
| Automations | ![](desktop-ui-parity/mac/automations.png) | ![](desktop-ui-parity/rust-before/automations.png) | ![](desktop-ui-parity/rust-after/automations.png) | Rounded card rows. The sample now holds the same 4 automations. Left: #904. |
| Settings | ![](desktop-ui-parity/mac/settings.png) | ![](desktop-ui-parity/rust-before/settings.png) | ![](desktop-ui-parity/rust-after/settings.png) | Not changed in this PR. Left: #905. |
| Onboarding | ![](desktop-ui-parity/mac/onboarding.png) | ![](desktop-ui-parity/rust-before/onboarding.png) | ![](desktop-ui-parity/rust-after/onboarding.png) | Not changed in this PR. Left: #905. |
| Pet | ![](desktop-ui-parity/mac/pet.png) | ![](desktop-ui-parity/rust-before/pet.png) | ![](desktop-ui-parity/rust-after/pet.png) | Not changed. The Rust preview uses a made-up sprite, the Mac one the stock Ghost. |
| Notifications | ![](desktop-ui-parity/mac/notifications.png) | ![](desktop-ui-parity/rust-before/notifications.png) | ![](desktop-ui-parity/rust-after/notifications.png) | Not changed. |
| Tray menu | none | ![](desktop-ui-parity/rust-before/tray-menu.png) | ![](desktop-ui-parity/rust-after/tray-menu.png) | Not changed. The Mac menu is an `NSMenu`, which cannot render offscreen, so it has no capture. |

## Views that exist only on the Mac

These have no Rust screen, so there is no before or after. Each is tracked in #902.

| View | Mac | Rust before | Rust after | What changed |
|---|---|---|---|---|
| Alerts | ![](desktop-ui-parity/mac/missing-alerts.png) | none | none | Missing in Rust, not built. #902. |
| Agents | ![](desktop-ui-parity/mac/missing-agents.png) | none | none | Missing in Rust, not built. #902. |
| Dashboards | ![](desktop-ui-parity/mac/missing-dashboard-window-dark.png) | none | none | Missing in Rust, not built. #902. |
| Memory | ![](desktop-ui-parity/mac/missing-memory-list-dark.png) | none | none | Missing in Rust, not built. #902. |
| Today | ![](desktop-ui-parity/mac/missing-today-brief.png) | none | none | Missing in Rust, not built. #902. |
| Timeline | ![](desktop-ui-parity/mac/missing-timeline.png) | none | none | Missing in Rust, not built. #902. |
| Transcripts | ![](desktop-ui-parity/mac/missing-transcripts.png) | none | none | Missing in Rust, not built. #902. |
| Screen captures | ![](desktop-ui-parity/mac/missing-screen-captures.png) | none | none | Missing in Rust, not built. #902. |
| Voice | none (the Mac preview has no single capture) | none | none | Missing in Rust. #902. |

## Differences fixed

- Chat: bubble, plain agent text, grey tool line and pill composer (`chat_view.rs`).
- Tasks and automations: card rows and the tasks heading (`tasks_view.rs`, `automations_view.rs`).
- Sample data: the Rust previews use the Mac sample's tasks, automations and chat (`previews.rs`).

These are drawing and sample-data changes with no logic, so there are no new unit tests. `cargo build`, `cargo test` and `cargo clippy --features previews` pass in `desktop/`.

## Differences that remain

| View | Difference | Reason | Issue |
|---|---|---|---|
| Chat | Header with avatar, avatars by messages, timestamps, collapsible tool rows with icons, markdown, attach and send buttons, approval cards. The Rust chat prints backticks as they are. | Features, and data the host does not send yet. | #901 |
| Navigation | The Mac has an icon rail with more views. Rust has a text sidebar with Chat, Tasks, Automations and Settings. | The other views are not built in Rust. | #902 |
| Inbox | Grouping by source, labels filter, search, Add task button, circle checkbox, chips, relative times, Open buttons, edit form. The Mac groups the 9 sample tasks under You, Watcher, Chat, Screen capture and Meeting. | Features. The task model has no source or link field. | #903 |
| Automations | Toggle, actions menu, detail view, New automation, Show logs, search, device name. | Features. | #904 |
| Settings and onboarding | The Mac has settings tabs and nine onboarding steps with icons and badges. Rust has one list and three steps. | A tab layout is a rewrite, and the missing steps are features. | #905 |
| Light theme | The Mac has light and dark. Rust has only dark. | Needs a palette type. | #906 |

## Not captured

- The Mac has no empty-chat capture (see the chat rows) and no tray menu capture, because an `NSMenu` does not render offscreen.
- The Mac has no popover or menu captures at all for the same reason.
- Light theme: the Mac has light captures (for example `inbox-light.png` in its preview set) but none are committed here, and Rust has no light theme to capture (#906).
- The chat before images use the old views with the new sample data, so the only differences between each before and after pair are the code changes in this PR.
