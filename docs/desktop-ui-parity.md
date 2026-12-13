# Desktop app UI parity with the Mac app

The Mac app is the reference. Issues #901 to #906 are built in one pull request, so the table below has a row for every view and state the desktop app draws.

## How the images are made

Both apps draw their screens offscreen from made-up data, so no image reads a real `~/.ironpet`. The desktop app does it with `cargo run -p ironpet-desktop --features previews -- --render-previews <dir>`, and with `--theme light` for the light set. The Mac app does it with `swift run IronPet --render-previews <dir>` from the same branch. The Rust sample follows the Mac sample where the Mac has one (the login-test chat, the inbox items, the automations, the journal days, the Slack captures), so the two sides show the same content.

Rust before is the base commit 8e3db2ef. It had no light theme, no Timeline and no Dashboards, so it has dark images for the few views it had.

The images here are scaled to 520 px on the long side, as PNG for the desktop app and JPEG for the Mac. To keep this folder under 6 MB, all dark images are committed and the light images are committed for six views only (chat, inbox, automations, Settings General, the onboarding agent step and alerts). The full-size dark and light sets for every row, with an `index.md` of the same table, are in `/Users/Shared/ironpet-901-906-parity/` on the machine that made them.

`none` in a Mac or before cell means no image exists, and the last column says why when the reason is not obvious. The Mac preview renderer cannot draw the tray menu or a system alert such as the forget confirmation. The Mac's own Screen step of the first run is drawn as the Apps step by its renderer, so that row has no Mac image.

## Views

| View | Issue | Mac | Rust before | Rust after, dark | Rust after, light | What changed |
|---|---|---|---|---|---|---|
| Chat, finished, sidebar open | #901 | ![Mac chat](desktop-ui-parity/mac/chat.jpg) | ![before chat](desktop-ui-parity/rust-before/chat.png) | ![after chat](desktop-ui-parity/rust-after/chat.png) | ![after chat light](desktop-ui-parity/rust-after/chat-light.png) | Header with the pet name, avatars, a clock under each message, tool calls folded into one row, markdown, send button. The Mac shows the pet picture, the Rust app a purple dot. |
| Chat, sidebar collapsed | #901 | ![Mac chat-collapsed](desktop-ui-parity/mac/chat-collapsed.jpg) | ![before chat-collapsed](desktop-ui-parity/rust-before/chat-collapsed.png) | ![after chat-collapsed](desktop-ui-parity/rust-after/chat-collapsed.png) | not committed | Same chat with the sidebar folded to icons. |
| Chat, working with an approval card | #901 | ![Mac chat-approval](desktop-ui-parity/mac/chat-approval.jpg) | ![before chat-approval](desktop-ui-parity/rust-before/chat-approval.png) | ![after chat-approval](desktop-ui-parity/rust-after/chat-approval.png) | not committed | Approval card with Allow and Deny. The Mac capture is the bare chat panel and has no light version. |
| Chat, tool row open | #901 | none | none | ![after chat-tools-open](desktop-ui-parity/rust-after/chat-tools-open.png) | not committed | A folded tool row opened to the host's text for each call. The Mac preview has no such state. |
| Chat, empty | #901 | none | ![before chat-empty](desktop-ui-parity/rust-before/chat-empty.png) | ![after chat-empty](desktop-ui-parity/rust-after/chat-empty.png) | not committed | The Mac preview has no empty chat. |
| Chat, files attached | #901 | ![Mac chat-attach](desktop-ui-parity/mac/chat-attach.jpg) | none | ![after chat-attach](desktop-ui-parity/rust-after/chat-attach.png) | not committed | Attach button opens a file dialog, chips show size and upload state. The Mac capture shows one pasted-text attachment and has no light version. |
| Chat, options popover | #901 | ![Mac chat-popover](desktop-ui-parity/mac/chat-popover.jpg) | none | ![after chat-popover](desktop-ui-parity/rust-after/chat-popover.png) | not committed | Project, agent, model and mode chips plus Open Settings. The Mac popover also has Voice model, Send voice notes automatically, New chat, Previous chats and Memory folder, which the desktop does not have. |
| Chat, voice recording | #902 | ![Mac chat-voice-recording](desktop-ui-parity/mac/chat-voice-recording.jpg) | none | ![after chat-voice-recording](desktop-ui-parity/rust-after/chat-voice-recording.png) | not committed | Microphone held down, 7 seconds in. The Mac draws a waveform and a stop button. |
| Chat, voice not available on the host | #902 | none | none | ![after chat-voice-unavailable](desktop-ui-parity/rust-after/chat-voice-unavailable.png) | not committed | A host without voice says so on the status line. The Mac records on the device, so it has no such state. |
| Inbox, by source | #903 | ![Mac inbox](desktop-ui-parity/mac/inbox.jpg) | ![before inbox](desktop-ui-parity/rust-before/inbox.png) | ![after inbox](desktop-ui-parity/rust-after/inbox.png) | ![after inbox light](desktop-ui-parity/rust-after/inbox-light.png) | Source groups in the Mac's order, circle checkbox, label chips, due date, relative age, Open button, Group by and Labels menus, search, Add task. |
| Inbox, by date | #903 | ![Mac inbox-date](desktop-ui-parity/mac/inbox-date.jpg) | none | ![after inbox-date](desktop-ui-parity/rust-after/inbox-date.png) | not committed | Today, Yesterday, This week and Earlier. The Mac groups by Overdue, Today, Tomorrow, Later and No due date. |
| Inbox, edit form | #903 | ![Mac inbox-edit](desktop-ui-parity/mac/inbox-edit.jpg) | none | ![after inbox-edit](desktop-ui-parity/rust-after/inbox-edit.png) | not committed | Title, notes, due date and labels, with Save, Cancel and Delete. The Mac capture has no light version. |
| Automations, list | #904 | ![Mac automations](desktop-ui-parity/mac/automations.jpg) | ![before automations](desktop-ui-parity/rust-before/automations.png) | ![after automations](desktop-ui-parity/rust-after/automations.png) | ![after automations light](desktop-ui-parity/rust-after/automations-light.png) | A switch on each row, the schedule, the next run as a relative time, the computer, search, Run now, Show details, Show logs. |
| Automations, detail with log | #904 | ![Mac automation-detail](desktop-ui-parity/mac/automation-detail.jpg) | none | ![after automation-detail](desktop-ui-parity/rust-after/automation-detail.png) | not committed | The detail view lists the latest runs from the host's log. |
| Automations, new automation | #904 | ![Mac automation-new](desktop-ui-parity/mac/automation-new.jpg) | none | ![after automation-new](desktop-ui-parity/rust-after/automation-new.png) | not committed | A form with a type, message, schedule and a host-side error line. The Mac edits the definition as JSON. |
| Automations, JSON | #904 | none | none | ![after automation-json](desktop-ui-parity/rust-after/automation-json.png) | not committed | Read-only copy of the host's list with Copy. The Mac opens automations.json in an editor, so it has no such view. |
| Settings, General | #905 | ![Mac settings-general](desktop-ui-parity/mac/settings-general.jpg) | ![before settings-general](desktop-ui-parity/rust-before/settings-general.png) | ![after settings-general](desktop-ui-parity/rust-after/settings-general.png) | ![after settings-general light](desktop-ui-parity/rust-after/settings-general-light.png) | Tabs. General holds appearance, the global hotkey and the pet. |
| Settings, Agent | #905 | none | none | ![after settings-agent](desktop-ui-parity/rust-after/settings-agent.png) | not committed | The Mac has no such tab. |
| Settings, Devices | #905 | ![Mac settings-devices](desktop-ui-parity/mac/settings-devices.jpg) | none | ![after settings-devices](desktop-ui-parity/rust-after/settings-devices.png) | not committed | The paired host and Unpair. The Mac tab pairs phones and other Macs. |
| Settings, Memory | #905 | ![Mac settings-memory](desktop-ui-parity/mac/settings-memory.jpg) | none | ![after settings-memory](desktop-ui-parity/rust-after/settings-memory.png) | not committed | Facts, export and forget. |
| Settings, Memory, forget confirmation | #905 | none | none | ![after settings-memory-confirm](desktop-ui-parity/rust-after/settings-memory-confirm.png) | not committed | The Mac asks with a system alert, which the preview renderer cannot draw. |
| Settings, Inbox | #905 | ![Mac settings-inbox](desktop-ui-parity/mac/settings-inbox.jpg) | none | ![after settings-inbox](desktop-ui-parity/rust-after/settings-inbox.png) | not committed | Review switches and sources. |
| Settings, Prompts | #905 | ![Mac settings-prompts](desktop-ui-parity/mac/settings-prompts.jpg) | none | ![after settings-prompts](desktop-ui-parity/rust-after/settings-prompts.png) | not committed | Editable prompt files. |
| Settings, Prompts, default changed | #905 | none | none | ![after settings-prompts-update](desktop-ui-parity/rust-after/settings-prompts-update.png) | not committed | A prompt whose default changed under the edit. The Mac has no capture of this state. |
| Settings, Writing style | #905 | ![Mac settings-writing-style](desktop-ui-parity/mac/settings-writing-style.jpg) | none | ![after settings-writing-style](desktop-ui-parity/rust-after/settings-writing-style.png) | not committed | Writing rules per scope. |
| Settings, Connections | #905 | ![Mac settings-connections](desktop-ui-parity/mac/settings-connections.jpg) | none | ![after settings-connections](desktop-ui-parity/rust-after/settings-connections.png) | not committed | Composio account. The Mac signs in through the browser, the desktop takes an API key. |
| Settings, Connections, no account | #905 | none | none | ![after settings-connections-signed-out](desktop-ui-parity/rust-after/settings-connections-signed-out.png) | not committed | The API key field. The Mac preview has no signed-out capture. |
| Settings, Voice | #905 | ![Mac settings-voice](desktop-ui-parity/mac/settings-voice.jpg) | none | ![after settings-voice](desktop-ui-parity/rust-after/settings-voice.png) | not committed | Voice key and test. The Mac also has the on-device Whisper model rows, which the desktop does not have. |
| Settings, Meetings | #905 | ![Mac settings-meetings](desktop-ui-parity/mac/settings-meetings.jpg) | none | ![after settings-meetings](desktop-ui-parity/rust-after/settings-meetings.png) | not committed | The Mac capture shows only the speaker section. The desktop has the transcript, call and recording switches, but not the speaker list or recordings. |
| Settings, Meetings, not available on the host | #905 | none | none | ![after settings-meetings-unavailable](desktop-ui-parity/rust-after/settings-meetings-unavailable.png) | not committed | A PC host has no meeting audio and says so. The Mac always has it. |
| Settings, Usage | #905 | ![Mac settings-usage](desktop-ui-parity/mac/settings-usage.jpg) | none | ![after settings-usage](desktop-ui-parity/rust-after/settings-usage.png) | not committed | Cost by feature and model. The Mac capture also has a chart and a range picker, and no light version. |
| Settings, Screen | #905 | ![Mac settings-screen](desktop-ui-parity/mac/settings-screen.jpg) | none | ![after settings-screen](desktop-ui-parity/rust-after/settings-screen.png) | not committed | Screen capture switches. |
| Settings, Screen, not available on the host | #905 | none | none | ![after settings-screen-unavailable](desktop-ui-parity/rust-after/settings-screen-unavailable.png) | not committed | A PC host has no screen capture and says so. |
| Onboarding, welcome | #905 | ![Mac onboarding-welcome](desktop-ui-parity/mac/onboarding-welcome.jpg) | none | ![after onboarding-welcome](desktop-ui-parity/rust-after/onboarding-welcome.png) | not committed | New step. |
| Onboarding, agent | #905 | ![Mac onboarding-agent](desktop-ui-parity/mac/onboarding-agent.jpg) | ![before onboarding-agent](desktop-ui-parity/rust-before/onboarding-agent.png) | ![after onboarding-agent](desktop-ui-parity/rust-after/onboarding-agent.png) | ![after onboarding-agent light](desktop-ui-parity/rust-after/onboarding-agent-light.png) | Progress bar, pet bubble, Detected badges, radio list, Not installed group. |
| Onboarding, sign in | #905 | ![Mac onboarding-sign-in](desktop-ui-parity/mac/onboarding-sign-in.jpg) | ![before onboarding-sign-in](desktop-ui-parity/rust-before/onboarding-sign-in.png) | ![after onboarding-sign-in](desktop-ui-parity/rust-after/onboarding-sign-in.png) | not committed | Sign-in steps for the chosen agent. The Mac step is a login screen. |
| Onboarding, apps | #905 | ![Mac onboarding-apps](desktop-ui-parity/mac/onboarding-apps.jpg) | none | ![after onboarding-apps](desktop-ui-parity/rust-after/onboarding-apps.png) | not committed | Connected apps list. |
| Onboarding, apps, no account | #905 | ![Mac onboarding-apps-signed-out](desktop-ui-parity/mac/onboarding-apps-signed-out.jpg) | none | ![after onboarding-apps-signed-out](desktop-ui-parity/rust-after/onboarding-apps-signed-out.png) | not committed | API key field instead of the browser sign-in. |
| Onboarding, voice | #905 | ![Mac onboarding-voice](desktop-ui-parity/mac/onboarding-voice.jpg) | none | ![after onboarding-voice](desktop-ui-parity/rust-after/onboarding-voice.png) | not committed | The Mac offers an on-device model download. The desktop sets the host's voice key. |
| Onboarding, screen | #905 | none | none | ![after onboarding-screen](desktop-ui-parity/rust-after/onboarding-screen.png) | not committed | The Mac has this step, but its preview renderer draws the Apps step in its place (the file is byte for byte the Apps capture), so there is no usable Mac image. The desktop shows the host's capture switch and how long to keep captures. |
| Onboarding, about you | #905 | ![Mac onboarding-about-you](desktop-ui-parity/mac/onboarding-about-you.jpg) | none | ![after onboarding-about-you](desktop-ui-parity/rust-after/onboarding-about-you.png) | not committed | Working hours. The Mac also takes free text. |
| Onboarding, about you, summary | #905 | ![Mac onboarding-about-you-summary](desktop-ui-parity/mac/onboarding-about-you-summary.jpg) | none | ![after onboarding-about-you-summary](desktop-ui-parity/rust-after/onboarding-about-you-summary.png) | not committed | The saved answers. |
| Onboarding, pet | #905 | ![Mac onboarding-pet](desktop-ui-parity/mac/onboarding-pet.jpg) | ![before onboarding-pet](desktop-ui-parity/rust-before/onboarding-pet.png) | ![after onboarding-pet](desktop-ui-parity/rust-after/onboarding-pet.png) | not committed | Radio list. |
| Onboarding, ready | #905 | ![Mac onboarding-ready](desktop-ui-parity/mac/onboarding-ready.jpg) | none | ![after onboarding-ready](desktop-ui-parity/rust-after/onboarding-ready.png) | not committed | New step. |
| Alerts | #902 | ![Mac alerts](desktop-ui-parity/mac/alerts.jpg) | none | ![after alerts](desktop-ui-parity/rust-after/alerts.png) | ![after alerts light](desktop-ui-parity/rust-after/alerts-light.png) | Read-only list with Dismiss. |
| Agents | #902 | ![Mac agents](desktop-ui-parity/mac/agents.jpg) | none | ![after agents](desktop-ui-parity/rust-after/agents.png) | not committed | Sessions that need you come first. |
| Today | #902 | ![Mac today](desktop-ui-parity/mac/today.jpg) | none | ![after today](desktop-ui-parity/rust-after/today.png) | not committed | The brief's lines and sections. |
| Memory | #902 | ![Mac memory](desktop-ui-parity/mac/memory.jpg) | none | ![after memory](desktop-ui-parity/rust-after/memory.png) | not committed | Pages with type, fact count and summary. |
| Transcripts | #902 | ![Mac transcripts](desktop-ui-parity/mac/transcripts.jpg) | none | ![after transcripts](desktop-ui-parity/rust-after/transcripts.png) | not committed | Meetings. Transcript opens the text below the list. |
| Timeline, days | #902 | ![Mac timeline](desktop-ui-parity/mac/timeline.jpg) | none | ![after timeline](desktop-ui-parity/rust-after/timeline.png) | not committed | Days from the host's journal, newest first. |
| Timeline, day open | #902 | ![Mac timeline-day](desktop-ui-parity/mac/timeline-day.jpg) | none | ![after timeline-day](desktop-ui-parity/rust-after/timeline-day.png) | not committed | Today's entry open. The Mac capture has no light version. |
| Timeline, journal off | #902 | ![Mac timeline-off](desktop-ui-parity/mac/timeline-off.jpg) | none | ![after timeline-off](desktop-ui-parity/rust-after/timeline-off.png) | not committed | The Mac capture is a journal with no days yet, not a journal that is off. It has no light version. |
| Screen, captures | #902 | ![Mac screen](desktop-ui-parity/mac/screen.jpg) | none | ![after screen](desktop-ui-parity/rust-after/screen.png) | not committed | List of captures with the app, window and age. |
| Screen, capture open | #902 | ![Mac screen-capture](desktop-ui-parity/mac/screen-capture.jpg) | none | ![after screen-capture](desktop-ui-parity/rust-after/screen-capture.png) | not committed | One capture with its text and Resume. |
| Screen, not available on the host | #902 | ![Mac screen-unavailable](desktop-ui-parity/mac/screen-unavailable.jpg) | none | ![after screen-unavailable](desktop-ui-parity/rust-after/screen-unavailable.png) | not committed | A PC host has no screen capture and says so. The Mac capture is the Screen view with capture switched off. It has no light version. |
| Dashboards, list | #902 | none | none | ![after dashboards](desktop-ui-parity/rust-after/dashboards.png) | not committed | The Mac lists each dashboard as its own sidebar item, so it has no list view. |
| Dashboards, release dashboard | #902 | ![Mac dashboard-view](desktop-ui-parity/mac/dashboard-view.jpg) | none | ![after dashboard-view](desktop-ui-parity/rust-after/dashboard-view.png) | not committed | Nodes drawn in a simpler form. The Mac sample is a different dashboard. |
| Dashboards, asks to run a command | #902 | ![Mac dashboard-approval](desktop-ui-parity/mac/dashboard-approval.jpg) | none | ![after dashboard-approval](desktop-ui-parity/rust-after/dashboard-approval.png) | not committed | Approval card. The Mac capture has no light version. |
| Notifications | #906 | ![Mac notifications](desktop-ui-parity/mac/notifications.jpg) | ![before notifications](desktop-ui-parity/rust-before/notifications.png) | ![after notifications](desktop-ui-parity/rust-after/notifications.png) | not committed | The OS draws the real toast. Light capture added. |
| Pet on a flat background | #906 | none | ![before pet](desktop-ui-parity/rust-before/pet.png) | ![after pet](desktop-ui-parity/rust-after/pet.png) | not committed | The Mac capture is an animated gif, so it is not paired. |
| Pet on the desktop | #906 | none | ![before pet-on-desktop](desktop-ui-parity/rust-before/pet-on-desktop.png) | ![after pet-on-desktop](desktop-ui-parity/rust-after/pet-on-desktop.png) | not committed | The Mac preview set has no such capture. |
| Tray menu | #906 | none | ![before tray-menu](desktop-ui-parity/rust-before/tray-menu.png) | ![after tray-menu](desktop-ui-parity/rust-after/tray-menu.png) | not committed | The OS draws the real menu, so the Mac preview cannot render an NSMenu. |

## What was built

- #906, light theme. `ui.rs` has one `Palette` with a dark and a light set. `ThemeChoice` (System, Light, Dark) is saved in `desktop-settings.json` and set in Settings, General. System follows the window appearance. A unit test checks the contrast of text, muted text, status colours and chips on every background in both sets.
- #901, chat. The header, avatars, clocks, folded tool rows, markdown and the send button come from `shell-core/src/transcript.rs`. Allow and Deny post to `/v1/chat/approvals/:id`. The attach button opens a file dialog and uploads each file with `POST /v1/uploads`, with a chip per file. The header button opens an options popover (project, agent, model and mode) that reads `GET /v1/chat/current` and writes `PATCH /v1/chat/options`.
- #902, the views. Alerts, Agents, Today, Memory and Transcripts are lists over existing GET routes (`shell-core/src/browse.rs`). Timeline reads the two journal routes below. Dashboards draws the node tree the host sends and sends clicks, field changes and approvals back. Screen lists captures, opens one, searches, pauses and resumes. Voice is a microphone button and spoken replies in the chat. The audio goes through `cpal` and the host's `GET /v1/voice` socket.
- #903, inbox. `shell-core/src/inbox.rs` groups by source or date, filters by label, searches and formats relative times. The edit form posts to `/v1/suggestions/:id/edit`.
- #904, automations. A switch on each row, the relative next run, the host's name as the computer, search, Run now, a detail view with the host's log, and a New automation form (type, message, schedule) that posts the definition and shows the host's refusal line by line. Show JSON opens a read-only copy of the host's list with Copy. Open automations.json asks `GET /v1/automations/file` for the path and opens it with the system's default app.
- #905, settings and first run. Settings has General, Memory, Inbox, Prompts, Writing style, Connections, Voice, Meetings, Usage, Screen, Agent and Devices tabs. The first run has nine steps in this order, with a progress bar and a pet bubble. They are Welcome, Agent, Sign in, Apps, Voice, Screen, About you, Pet and Ready. A tab or step that needs something the host does not have says so where the control would be.

### Host routes added

The routes are in `docs/protocol.md`, section "Routes for the desktop app". Every write is for the desktop app on the host's own machine (kind `windows`, paired and calling on loopback with no forwarding header), and any other caller gets `403` with `desktop_only`. The journal reads need the device's `screen` scope. The Mac's own behaviour does not change.

- Journal. `GET /v1/journal/days`, `GET /v1/journal/:day` and `POST /v1/journal/clear`.
- Prompts and writing rules. Read, save, reset and keep routes for `/v1/prompts`, and list, add, edit, switch and delete routes for `/v1/writing-style`.
- `GET /v1/automations/file`, the path of `automations.json`.
- Settings. `GET` and `PATCH /v1/settings` take the keys the Mac's Settings pages and onboarding steps edit (`RemoteDesktopHost.desktopKeys`), and the answer carries `host: {memory, journal, screen, meeting_recording}` so a page can say why a control does nothing.
- Memory. `POST /v1/memory/facts`, `GET /v1/memory/export` and `POST /v1/memory/forget-all`.
- `POST /v1/screen/resume`, `POST /v1/screen/captures/delete`, `POST /v1/inbox/review` and `POST /v1/settings/voice-test`. The destructive ones need `{"confirm": true}` in the body.
- Composio. `GET /v1/composio`, `PUT /v1/composio/key`, `DELETE /v1/composio` and the connect and disconnect routes for each app.

### Host parts added

`HostApp` now builds the parts of the Mac app that are data and agent work, so the routes above have something to ask. They are an `EntityMemoryStore` behind the memory tools and routes, a `JournalAPI` over a `JournalStore` (the journal reader), an `InboxReviewer` for Review all now, a `ComposioAPI` with its credential store, and a `FileSecretStore`. The file secret store keeps one file per secret in `~/.ironpet/secrets/`. On Windows it encrypts the bytes with DPAPI, and elsewhere it relies on owner-only file permissions. `MeetingsAPI.recordingSupported` tells the desktop app whether the host can record audio.

Host tests are in `Tests/IronPetTests/RemoteDesktopHostTests.swift` and `Tests/IronPetHostTests/HostSmokeTests.swift`. The desktop's own logic has unit tests next to it in `desktop/shell-core/src` (theme choice and contrast, grouping, filters, search, relative times, the edit form, tool folding, the clock, markdown, approvals, automation search and next-run text, the onboarding step order, the settings tabs and the row builders for each view).

## Remaining differences

- The PC host has no screen capture and no meeting audio adapters. Their routes answer `503` ("... is not available on this host") and the Screen view, the Screen and Meetings settings tabs and the Screen onboarding step say so.
- Meetings settings has the transcript, call and recording switches but not the Mac's speaker list or the recordings.
- The chat options popover has project, agent, model and mode. The Mac's Voice model row, Send voice notes automatically and the New chat, Previous chats and Memory folder buttons are not in it.
- Settings, Voice has the host's voice server and key. The Mac's on-device Whisper model rows are not in it.
- Dashboards draws the node kinds the host sends in a simpler form. A web node and a terminal node point to the Mac, a slider is a bar with minus and plus buttons, an SF Symbol is shown as a letter or not at all, and a right-click menu is a small button on the row.
- Timeline has no jump to a day and no Write again.
- About you reads free text only for the working hours. Other free text (80 characters at most) goes to the host's memory with the answer and changes no setting.
- The microphone and speaker paths (`cpal`) are checked only by unit tests of the audio logic, not on a real device.
- The Windows branch of the secret store (DPAPI, in Swift for the host and in `desktop/shell-core/src/secret.rs` for the desktop's own token) is compiled only by the Windows CI job.
- The pet, the tray menu and the notification previews use their own colours, because the operating system draws the tray menu and the toasts.
- Connections signs in with a Composio API key. The Mac's browser sign-in is not served to the desktop.

## Issues

- #901 done
- #902 done
- #903 done
- #904 done
- #905 done
- #906 done
