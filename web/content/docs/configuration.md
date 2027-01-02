---
title: Configuration
description: Every key in ~/.ironpet/config.json, with its default.
section: Reference
order: 17
---

Most settings are in the Settings window (<kbd>⌘,</kbd> or right-click your pet → Settings…), where you can rename the pet, pick another from the pet gallery, change or turn off shortcuts, tune reminders and turn integrations on. Everything is stored in `~/.ironpet/config.json`, which you can also edit by hand or keep in your dotfiles. Changes apply within a couple of seconds.

Chat agents can also read and change settings live through ironpet's MCP tools (`settings_list`, `settings_get`, `settings_set`) and manage known meeting speakers (`settings_speakers_list`, `settings_speakers_rename`, `settings_speakers_forget`). Secrets and voiceprint data are never returned, and sensitive changes (forgetting a voice, turning on capture/control/network switches, or weakening privacy guards) ask for your approval in a bubble first.

List only the keys you want to change. Anything missing uses the default.

## Defaults

```json
{
  "pet": { "name": "Ghost", "sprite": "~/.ironpet/pet/spritesheet.png" },
  "hotkeys": {
    "chat": "cmd+opt+g",
    "captureWindow": "cmd+opt+shift+g",
    "captureRegion": "cmd+opt+ctrl+g",
    "voice": "cmd+opt+v",
    "meeting": "",
    "voiceMode": "ctrl+shift+v",
    "dictation": "ctrl+opt+space",
    "replyDraft": "ctrl+opt+r",
    "desktopAgent": "ctrl+opt+d",
    "copyVersion": ""
  },
  "reminders": { "paused": false, "idleResetMinutes": 5, "snoozeMinutes": 10 },
  "nudges": { "mode": "proactive", "workHours": { "enabled": false, "start": "09:00", "end": "18:00", "weekdays": ["mon", "tue", "wed", "thu", "fri"] } },
  "automations": { "logRetentionDays": 14, "autoFix": true, "autoApprove": false, "autoApproveBubbles": true, "ownRunLimit": 50, "keptThreads": 50, "runTimeoutSeconds": 900 },
  "skills": { "autoUpdate": true },
  "terminal": { "windowsShell": "powershell" },
  "tasks": { "meetingSuggestions": true, "meetingSuggestionBubbles": true, "inboxScan": false, "inboxScanMinutes": 30, "inboxScanScreen": false, "inboxScanBubbles": true, "inboxReview": false, "inboxReviewMinutes": 60 },
  "jobs": { "maxRunning": 3, "permissionTimeoutMinutes": 10, "turnTimeoutMinutes": 60, "retentionDays": 30 },
  "welcomeBack": { "enabled": true },
  "window": { "autoHide": false, "keepOnTop": true, "showPet": true, "appearance": "system", "textSize": "medium", "petSize": "medium", "sidebarCollapsed": false },
  "onboardingDone": false,
  "integrations": { "trackAgents": true, "shareMCPSignIns": false },
  "voice": { "enabled": false, "baseUrl": "http://localhost:8000/v1", "model": "mlx-community/parakeet-tdt-0.6b-v3", "holdToTalk": true, "provider": "server", "removeFillerWords": true },
  "speech": { "model": "mlx-community/Kokoro-82M-bf16", "voice": "am_puck", "speed": 1.0 },
  "voiceMode": { "silenceSeconds": 20, "endPauseSeconds": 2.5, "speakJobUpdates": true, "wakeWord": false },
  "meetings": { "enabled": false, "lastApp": "", "summaryAgent": "claude", "summaryModel": null, "autoSummary": true, "offerToRecordCalls": true, "suggestRoomRecordings": false, "ignoredMicApps": [], "recogniseSpeakers": false, "transcriptCharacters": 300000 },
  "telegram": { "enabled": false, "allowedUsers": [] },
  "screenCapture": { "enabled": false, "ocr": false, "retentionDays": 30, "excludedApps": [] },
  "review": { "enabled": true, "weekday": 6, "hour": 16, "minute": 0, "projectRules": [] },
  "desktopControl": { "enabled": false, "speech": { "provider": "onDevice" }, "agentEndPauseSeconds": 1.1, "agentProvider": "anthropic", "agentModel": "", "companion": "flame", "flameHome": { "displayID": "<display UUID>", "x": 0.9, "y": 0.2 }, "stopWords": ["stop", "cancel", "abort", "halt", "nevermind", "never mind", "forget it"], "waitWords": ["wait", "pause", "hold on", "hang on", "hold up", "one second", "one sec"], "agentEffort": "low", "agentEffortMax": "high", "wakeWord": false },
  "memory": { "reflect": true, "learnFromMeetings": true, "reflectAgent": null, "reflectModel": null, "digestMinutes": 60, "learnFromScreen": false, "maxClaimsPerEntity": 30, "reflectMaxNotes": 8, "reflectMaxInputChars": 24000, "reflectTimeoutSeconds": 180, "recallBytesMe": 4000, "recallBytesProject": 6000, "recallBytesPeople": 2000, "autoRecall": true, "autoRecallTokens": 400, "noteMaxLength": 240 },
  "replyDraft": { "agent": null, "model": null, "myNames": [] },
  "remote": { "enabled": false, "port": 47380, "address": "", "machineName": "" },
  "updates": { "checkAutomatically": true, "installAutomatically": true },
  "chat": { "background": "default", "pasteAttachmentChars": 4000, "pasteAttachmentLines": 60, "sessionRolloverMB": 50, "sessionRetentionDays": 14 },
  "openIn": "auto",
  "editors": [{ "name": "My IDE", "bundleId": "com.x.ide", "urlTemplate": "myide://open?path={cwd}" }]
}
```

`editors` is empty by default; the entry above is an example. `pet.sprite`, `chat.customImage`, `meetings.summaryModel`, `memory.reflectAgent`, `memory.reflectModel`, `replyDraft.agent` and `replyDraft.model` have no value until you set one. A value outside a setting's range is clamped to the nearest end of it.

If the file doesn't parse, ironpet uses the defaults and shows the error at the bottom of Settings. Saving from Settings then first copies your file to `config.invalid.json`.

## Pet

`pet.name` is the pet's name (empty goes back to `Ghost`). `pet.sprite` is the path to a sprite sheet; unset, ironpet uses `~/.ironpet/pet/spritesheet.png` when it exists and the bundled Ghost otherwise. See [Pets](/docs/pets/).

## Shortcuts

Change shortcuts in **Settings → Keyboard shortcuts**; see [Using ironpet](/docs/using-ironpet/#keyboard-shortcuts). The ten global shortcuts (`hotkeys`) combine `cmd`, `opt`, `ctrl` and `shift` with a letter, digit, punctuation key, `space`, `return`, `tab`, `escape`, an arrow, `f1` to `f12`, or one of the ISO and JIS keys `section` (§), `yen`, `underscore`, `keypad-comma`, `eisu` and `kana`. Each needs at least one of `cmd`, `opt` or `ctrl`; function keys and `section` can stand alone. An empty string turns a shortcut off.

| Key | Default | Does |
| --- | --- | --- |
| `chat` | `cmd+opt+g` | Opens the ironpet window on Chat |
| `captureWindow` | `cmd+opt+shift+g` | Captures the front window into a chat. See [Screen help](/docs/screen/) |
| `captureRegion` | `cmd+opt+ctrl+g` | Captures a region you drag into a chat |
| `voice` | `cmd+opt+v` | Records a voice note. Only while voice notes are on. See [Voice notes](/docs/voice/#voice-notes) |
| `voiceMode` | `ctrl+shift+v` | Starts or stops voice mode in the chat. Only while voice notes are on. The old default `cmd+opt+ctrl+v` moves to this one. See [Talking to the chat](/docs/voice/#talking-to-the-chat) |
| `dictation` | `ctrl+opt+space` | Dictates into the focused text field in any app. Also accepts `fn` for Fn hold-to-talk. Only while voice notes are on. See [Dictation in other apps](/docs/voice/#dictation-in-other-apps) |
| `replyDraft` | `ctrl+opt+r` | Reads the conversation in the front window and writes a reply into the focused message field, or rewrites the selection. Empty turns it off. Needs Accessibility, not the screen capture switch. See [Fill this field](/docs/using-ironpet/#fill-this-field) |
| `meeting` | none | Starts or stops a meeting transcript. Only while meeting transcripts are on. See [Meetings](/docs/meetings/) |
| `copyVersion` | none | Copies the app version and commit to the clipboard |

Every other shortcut is in `shortcuts`, an object from a shortcut id to its keys. It holds only the shortcuts you changed, so it is empty by default. An empty string turns that shortcut off. An id that is not a shortcut, or keys that cannot be read, are dropped when the file loads. The ids are the ones in the Keyboard shortcuts page:

| Id | Default | Does |
| --- | --- | --- |
| `listening.stopVoiceNote`, `listening.cancelVoiceNote`, `listening.cancelSpokenMessage`, `listening.stopDesktopAgent`, `listening.cancelReplyDraft` | `return`, `escape`, `escape`, `escape`, `escape` | Keys held only while ironpet records or drafts. A voice note held with the voice shortcut also takes them with its modifiers |
| `app.settings`, `app.quit`, `app.close`, `app.newChat` | `cmd+,`, `cmd+q`, `cmd+w`, `cmd+n` | Menu shortcuts in every ironpet window |
| `app.textBigger`, `app.textSmaller`, `app.textActualSize` | `cmd+=` (shown as ⌘+), `cmd+-`, `cmd+0` | The View menu. The bigger key also works without Shift in the ironpet window |
| `app.undo`, `app.redo`, `app.cut`, `app.copy`, `app.paste`, `app.pasteMatchStyle`, `app.selectAll` | `cmd+z`, `cmd+shift+z`, `cmd+x`, `cmd+c`, `cmd+v`, `cmd+opt+shift+v`, `cmd+a` | The Edit menu. `app.paste` also attaches an image or a long text in the chat |
| `window.actionPicker` | `cmd+shift+p` | Opens the action picker in the ironpet window |
| `window.sidebarRow` | `cmd` | Modifiers only. With a digit from 1 to 9 they open that sidebar row, so `ctrl+opt` gives ⌃⌥1 to ⌃⌥9 |
| `window.toggleSidebar` | `cmd+ctrl+s` | Collapses or expands the sidebar |
| `chat.find`, `chat.allow`, `chat.previousQuestion`, `chat.nextQuestion`, `chat.stopOrClose` | `cmd+f`, `cmd+return`, `left`, `right`, `escape` | Chat |
| `memory.search`, `memory.back`, `dashboard.back`, `editors.save` | `cmd+f`, `cmd+[`, `cmd+[`, `cmd+return` | Memory, dashboards and the editors for notes, pages and messages |

A shortcut can use a key another scope uses, but not one in an overlapping scope. The scopes are Anywhere, While listening, Any IronPet window, Main window, Chat, Memory, Dashboard and Editors. Chat, Memory and Dashboard do not overlap each other, and Editors overlaps only the main window and Any IronPet window. Bare keys work only for Return, Esc, Tab and the arrows, and not in Anywhere rows.

## Chat

- **Chat background** (`chat.background`) is `"default"` (plain), one of `"dusk"` (a plain gradient), `"paws"`, `"ghosts"`, `"chatter"`, `"leaves"` (the same pattern of small line drawings in different colours), or `"custom"` with `chat.customImage` naming a file in `~/.ironpet/backgrounds`. An unknown name, or `"custom"` without an image, falls back to `"default"`. It shows behind the ironpet window and the Settings window. Settings → General → Chat background sets all of this and copies a PNG or JPEG you choose into that folder.
- **Pasted text** (`chat.pasteAttachmentChars` and `chat.pasteAttachmentLines`, defaults 4000 and 60, ranges 500 to 100,000 characters and 10 to 2,000 lines): a paste over either limit becomes a `pasted-text.txt` attachment instead of staying in the input. Settings → General sets both.
- **Built-in agent provider** (`chat.builtinProvider`, default `anthropic`): the model provider the built-in agent uses, `anthropic`, `openai` or `openrouter`. API keys and ChatGPT OAuth tokens are not settings — they live in the Keychain item `ironpet.builtin-agent`. Settings → General → Built-in agent sets both.
- **Built-in agent OpenAI authentication** (`chat.builtinOpenAIAuth`, default `apiKey`): when `chat.builtinProvider` is `openai`, choose `apiKey` (OpenAI Platform API key) or `chatgpt` (**Sign in with ChatGPT**, using a ChatGPT Plus or Pro subscription via browser OAuth). Settings → General → Built-in agent and onboarding both set this.
- **Agent programs** (`chat.agentPrograms`, default empty): the program ironpet runs for an agent, keyed by agent id, for example `{"claude": "/opt/bin/my-claude"}`. The value is a command name on your login-shell `PATH` or an absolute path. A missing or empty entry means the agent's own command (`claude`, `codex`, and so on). The setting applies to chats, background jobs, automations and summaries, and is read each time a session starts, so a change needs no restart and running chats keep their program. A value that is not an executable never falls back to the default: Settings marks it in red and starting a chat fails with an error naming the value. An agent with a valid configured program counts as installed even when its default command is not on the `PATH`. Hooks still check for the default command. Settings → General → Agent programs sets all of this. The desktop app has the same group in Settings → General, also for a server on another computer.
- **Long chats** (`chat.sessionRolloverMB`, 1 to 10,000, default 50, and `chat.sessionRetentionDays`, 1 to 365, default 14): Claude Code keeps every session in one file that only grows, even after compaction. When the file of a chat's session passes `sessionRolloverMB` megabytes and the chat is idle (no turn, approval, form or queued message), ironpet asks the old session for a short summary, then starts the next message in a fresh agent session. That first message carries the memory notes, the summary, the last 10 messages and a pointer to `memory_search`. The chat stays one thread, with one line saying a fresh session started. Transcripts of the sessions a chat left are deleted `sessionRetentionDays` days after their last write. Agents other than Claude Code are not rolled over. A `session: "fork"` automation run deletes its own copy of the transcript when it finishes.

## Window

- **Appearance** (`window.appearance`) is `"system"`, `"light"` or `"dark"`. It applies to the pet, bubbles and windows. Settings → General.
- **Text size** (`window.textSize`) is `"small"`, `"medium"` (default), `"large"` or `"extraLarge"`. It scales text across the ironpet window (Chat and every sidebar section). Unknown values fall back to `"medium"`. Set it in **Settings → General → App**, or use the **View** menu (**Make Text Bigger** <kbd>⌘+</kbd>, or <kbd>⌘=</kbd> in the ironpet window; **Make Text Smaller** <kbd>⌘-</kbd>; **Actual Size** <kbd>⌘0</kbd>).
- **Window auto-hide** (`window.autoHide`, off by default) hides the ironpet window on every section when another app becomes active, and shows it again, on the same section and at the same place, when ironpet is activated (pet click, shortcut, menu bar item). A window you closed with <kbd>Esc</kbd> or the close button stays closed. It doesn't hide while an ironpet sheet, alert or open panel is up, a file drag is over the chat, a screen capture is running, or a voice note is being recorded or transcribed. The voice shortcut shows a hidden window as before. A running chat turn carries on while the window is hidden. Settings → General → "Auto-hide chat when not in focus" sets it, and a change applies at once.
- **Keep on top** (`window.keepOnTop`, on by default) keeps the pet and its speech bubbles above other apps' windows and on every Space, full-screen apps included. Off, the pet is a normal window: other apps can cover it and it stays on its own Space. It is independent of auto-hide, and the chat window is always a normal window. The meeting recording panel, the voice pill and the dictation indicator keep floating either way. Settings → General → "Keep pet always on top" sets it, and a change applies at once.
- **Pet size** (`window.petSize`, `medium` by default) is `small`, `medium` or `large`, which draws the pet at 0.48, 0.6 or 0.75 of its 192 by 208 sprite cell. The badge, the speech bubbles and the selection ring scale with the pet, and a resize keeps the pet's bottom-right corner where it was. It is kept on this computer. Settings → General → "Pet size" sets it, and a change applies at once. An unknown value reads as `medium`.
- **Show pet on screen** (`window.showPet`, on by default) controls whether the floating pet window(s) are shown. Turning it off enters **menu bar mode**: every pet window hides, ironpet stays in the Dock and in Cmd+Tab, choosing it there opens the ironpet window on the section it last showed, and it shows a monochrome template icon in the macOS menu bar with state and attention count. Left-clicking the icon opens Chat; right-clicking opens a menu with Inbox, Agents, Alerts, Dashboards, screen capture, contextual controls, extra enabled agents, **Show pet on screen**, Settings, and Quit. Speech bubbles, approvals, alerts, and the meeting panel anchor beneath the menu bar icon while the pet is hidden. Turning it back on restores every pet at its last saved position. Settings → General → "Show pet on screen" (or the pet / menu bar menu) sets it, and a change applies at once.
- **Pet position** (`pet.origin` and `pet.agentOrigins`) stores the screen coordinates of the default pet and additional agent pets when you drag them.
- **Sidebar collapsed** (`window.sidebarCollapsed`, off by default) and **Onboarding done** (`onboardingDone`, off by default) record sidebar collapse state and whether first-run onboarding finished.
- **Pet position** (`pet.origin` and `pet.agentOrigins`) stores the screen coordinates of the default pet and additional agent pets when you drag them.
- **Sidebar collapsed** (`window.sidebarCollapsed`, off by default) and **Onboarding done** (`onboardingDone`, off by default) record sidebar collapse state and whether first-run onboarding finished.

## Opening sessions

**Open sessions in** (`openIn`) is `"auto"`, which opens the app that started the agent (found by walking the agent's parent processes), or the bundle id of a fixed app such as `"dev.zed.Zed"`. The picker in Settings → General offers Cursor, VS Code, Zed, Band, Windsurf, Xcode, Finder, Orca, cmux, T3 Code, herdr, Claude and Codex when installed, plus your `editors` entries. The desktop app's picker lists the apps installed on the server's computer, and Open works only in the ironpet app on that computer. Orca opens the session's worktree. cmux, T3 Code, herdr, Claude and Codex open the exact tab or thread of the session when the hook saw its id, and otherwise only bring the app forward.

Each `editors` entry has a `name`, a `bundleId` and an optional `urlTemplate`. Entries without a name or bundle id are ignored. In `urlTemplate`, `{cwd}` becomes the percent-encoded session folder and `{session}` the agent's session id. Without a template the folder is opened with the app.

## Reminders and automations

- **Reminders and alerts** live in `automations.json`; see [Automations](/docs/automations/). `config.json` keeps `reminders.idleResetMinutes` (default 5, at least 1), how long away from the keyboard resets every reminder, and `reminders.snoozeMinutes` (default 10, at least 1). Older `reminders.water`, `stretch`, `eyes` and `integrations.githubAlerts` keys still load, but are only read once, on the first launch with automations. `reminders.paused` still loads but is no longer read; pause reminders under right-click → Automations.
- **Nudges** (`nudges`, also Settings → Automations → Nudges) decide when the pet speaks up on its own. `nudges.mode` is `proactive` (default, the behaviour of earlier versions) or `quiet`, which holds back the welcome-back summary and new task suggestion bubbles. `nudges.workHours` is off by default. With `enabled` on, reminders and those bubbles wait outside the window from `start` to `end` (24-hour `HH:mm` on this Mac's clock, an `end` before the `start` runs past midnight) on the listed `weekdays` (`mon` to `sun`). Reminders count their interval again when the hours begin, so they do not all go out at once. Approvals, failures and automations you scheduled are never held back. An unreadable time falls back to 09:00 and 18:00. The About you step in onboarding sets these.
- **Automations** (`automations`):
  - `logRetentionDays` (1 to 365, default 14) is how long run logs are kept.
  - `autoFix` (on by default) asks the chat agent to fix a failing automation.
  - `autoApprove` (off by default) skips the Approve bubble for agent-written shell commands, scripts and prompts.
  - `autoApproveBubbles` (on by default) shows the "Auto-approved" bubble; off still records the notification.
  - `ownRunLimit` (1 to 500, default 50) is how many runs one automation's own thread takes before it starts fresh, for agents without a readable transcript.
  - `keptThreads` (1 to 500, default 50) is how many threads each automation keeps.
  - `runTimeoutSeconds` (60 to 7,200, default 900) is how long an automation's agent run may take.
- **Terminal** (`terminal.windowsShell`, `"powershell"` by default): the shell that a dashboard's terminal uses on a Windows server. `"powershell"` is `pwsh.exe` when it is on the PATH and Windows PowerShell otherwise. `"cmd"` is `cmd.exe`. Any other value counts as `"powershell"`. It has no setting in the apps, and other systems ignore it. See [Dashboards](/docs/dashboards/).
- **Skills** (`skills.autoUpdate`, on by default): install missing skills and update installed ones at launch for the agents found on your Mac. Settings → General → Skills.

## Inbox and background jobs

- **Inbox** (`tasks`):
  - `meetingSuggestions` (on by default) offers a meeting's action items to the Inbox, and `meetingSuggestionBubbles` (on by default) shows the "From your meeting" bubble for them.
  - `inboxScan` (off by default) is Add from chats, `meetingSuggestions` (on by default) is Add from meetings, `inboxScanMinutes` (5 to 1,440, default 30) is how often it runs, `inboxScanScreen` (off by default) also reads new screen captures, and `inboxScanBubbles` (on by default) shows the bubble for items it adds. See [Inbox](/docs/inbox/).
  - `inboxReview` (off by default) turns on the Inbox review that checks open items at their source, and `inboxReviewMinutes` (15 to 1,440, default 60) is how often it runs. See [Inbox](/docs/inbox/).
- **Background jobs** (`jobs`):
  - `maxRunning` (1 to 5, default 3) is how many run at once.
  - `permissionTimeoutMinutes` (1 to 1440, default 10) is how long a permission request from a job or an automation's own session waits before the agent gets its reject option.
  - `turnTimeoutMinutes` (1 to 1440, default 60) is how long one job's agent may run before ironpet stops it.
  - `retentionDays` (1 to 365, default 30) is how long finished jobs are kept.

  See [Background jobs](/docs/automations/#background-jobs).

## Battery and Low Power Mode

ironpet checks its background timers less often when your Mac is not plugged in. The wait is twice as long on battery, and four times as long in Low Power Mode or when macOS reports a serious or critical thermal state. This covers the hand-edit checks of `config.json`, the automations and the dashboards (every 2 seconds on AC power), the Inbox and journal checks, and the update check for a quiet moment. A hand edit to `config.json` can take up to 8 seconds to apply in Low Power Mode. Automations still run on time, and nothing you are waiting on is slowed: a chat turn, dictation, a voice note and a meeting or call recording. There is no setting for this.

## Welcome back

`welcomeBack.enabled` (on by default) shows the summary bubble when you return. How long counts as away is `reminders.idleResetMinutes`. See [Notifications](/docs/notifications/#welcome-back).

## Integrations

- `integrations.trackAgents` (on by default) turns agent watching on or off as a whole. Off removes ironpet's hooks from every agent's config and hides the Agents section on the Mac and the iPhone. See [Agents](/docs/agents/).
- Which agents are watched is stored in `integrations.cursorHooks`, `integrations.claudeHooks` and `integrations.hooks` (for the others, such as `{ "codex": true }`; the ids are `codex`, `gemini`, `copilot` and `pi`). Set them with the **Watch** switches in Settings → General → Watch sessions.
- `integrations.shareMCPSignIns` (off by default) copies your MCP sign-ins into each chat's folder. See [Chat](/docs/chat/#mcp-servers).
- **Telegram** (`telegram`) is covered in [Telegram](/docs/telegram/). The bot token is not in this file; it's stored in the Keychain.

- **API keys** (`apiKeys`): `keys` lists each saved key's `id` and `title`, and `selected` maps a feature (`voice`, `builtinAnthropic`, `builtinOpenAI`, `builtinOpenRouter`, `desktopAgent`, `composio`) to a key id. Never a key value. Manage them in Settings → API keys; see [API keys](/docs/api-keys/).

## Updates

`updates.checkAutomatically` (on) asks GitHub once a day whether a newer release exists. `updates.installAutomatically` (on) downloads it in the background and installs it when no agent turn, voice note or meeting recording is running, or when you click the arrow badge on the pet. Both are in Settings → General → Updates, with **Check now**. A build from `scripts/install.sh` never updates. See [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md).

## Remote API

`remote.enabled` (off by default) turns on the listener for a paired iPhone, a desktop app or another Mac. A Mac that pairs to another Mac needs it on only on the Mac it pairs to.

- `port` defaults to 47380, from 1024 to 65535. Ports 47321 to 47340 aren't allowed; a port outside the range or in that block goes back to 47380.
- `address`: empty uses the first line of the Network list in Settings → Devices, Tailscale first. Otherwise an address from that list, an IPv4 address of this Mac, or the URL of your own HTTPS front such as `https://mac.tailnet.ts.net`. A Tailscale name (the Network list shows it as MagicDNS) listens on the Tailscale address. While Tailscale is not connected, ironpet listens on 127.0.0.1 only, and Settings → Devices says so. ironpet reads Tailscale at start, after a wake and when the network changes, so the listener follows without opening the page. An older `remote.baseUrl` moves to `address` when the config loads.
- `machineName`: empty uses the name from System Settings.

Pair, revoke and remove devices in Settings → Devices, including another Mac (Pair with another Mac, a server-to-server feature of the Mac app). The page lists each paired device with its status. See [iPhone › Server with server](/docs/iphone/#server-with-server), [iPhone](/docs/iphone/), [SPEC.md › Remote API](https://github.com/irtazahashmi/ironpet/blob/main/SPEC.md#remote-api) and [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md).

## Voice, screen and meetings

- **Voice** (`voice`) is covered in [Voice notes](/docs/voice/#voice-notes), **speech** (`speech`, including `speech.voice` and `speech.speed`) in [Spoken replies](/docs/voice/#spoken-replies), and **spoken messages** (`voiceMode`, `hotkeys.voiceMode`) in [Talking to the chat](/docs/voice/#talking-to-the-chat). The API key is not in this file; it's stored in the Keychain. Older `speech.speakReplies`, `speech.enabled` and `voiceMode.enabled` keys are ignored.
- **Screen capture** (`screenCapture`) and **desktop control** (`desktopControl`) are covered in [Screen help](/docs/screen/) and [Desktop control](/docs/desktop/). Both are off by default. `desktopControl.flameHome` is where you dragged the flame to rest: a display UUID and the flame's centre as fractions of that display's visible frame. Leave it out, or use **Reset flame position** in Settings, to rest beside the pet. `desktopControl.saveFramesFolder` is a folder where the helper saves each picture it sends to its model, with a JSON of its facts, for troubleshooting. Empty (the default) is off, and the environment variable `IRONPET_SAVE_FRAMES` wins when it is set. The pictures show your screen, so turn it off and delete the folder when you are done. `desktopControl.stopWords` and `desktopControl.waitWords` are the words that stop and pause a running helper task when a sentence starts with one. A missing key keeps the defaults shown above, and an empty list (`[]`) turns that interrupt off. Entries are lowercase words or phrases of up to four words and 30 characters, up to 20 per list; a word in both lists counts as a stop word. Edit them in Settings under Desktop agent, "Talking to the helper". `desktopControl.agentEffort` (`low`, `medium` or `high`, default `low`) is the effort the helper's model starts each request at, and `desktopControl.agentEffortMax` (default `high`) is the highest level the model may set for itself with `set_effort`. A start above the maximum is held to it, and lowering the maximum lowers the start with it. Both are the two pickers "Effort at start" and "Highest effort" in Settings under Desktop agent.
- **Weekly review** (`review`) is covered in [Weekly review](/docs/weekly-review/). `weekday` counts from 1 for Sunday to 7 for Saturday, so the default 6 is Friday. `projectRules` is a list of `{ "pattern": "github.com/acme/*", "project": "Acme" }`. The review runs only while screen capture is on.
- **Meetings** (`meetings`, `hotkeys.meeting`) are covered in [Meetings](/docs/meetings/#settings). `meetings.ignoredMicApps` (empty by default) lists apps whose microphone use is never a call; it also stops them holding back spoken replies, and works with meetings off.

## Journal

`journal` controls the daily journal. See [Journal](/docs/journal/).

- `enabled` (default `true`) writes a journal entry for each day. Screen text is used only when screen capture is on.
- `retentionDays` (7 to 3650, default 365) is how long entries are kept. It is separate from `screenCapture.retentionDays`.

## Reply drafts

- `agent` is `null` (or empty) for the agent of the active chat, or an agent id to have that agent write the drafts. Settings → General shows it as "Reply draft agent" under the Fill this field shortcut. IronPet Desktop on macOS shows the agent, the model and the names under Settings → General → Shortcuts too. The daily job that learns writing rules from your sent messages uses the same agent.
- On Windows the same settings apply, and the name is the Windows account name. The settings are not available on Linux.
- `model` is `null` for the agent's cheap model (`haiku` for Claude Code, the default for the others), `"default"` for the agent's own default, or a model id such as `sonnet` or `opus`. Without `agent`, the id goes to the active chat's agent.
- `myNames` (empty by default) lists the names you appear under in chat apps, such as a Slack display name. Settings → General shows it as "Names in chat apps". Your Mac account's full name is always used too. Every draft is written as you, and when the last message in the chat is your own, the draft is a short follow-up or nothing.
- If the picked agent is not installed, the draft fails at once and the message names Settings.

## Memory

- `reflect` (on by default) learns from chats and automation answers.
- `learnFromMeetings` (on by default) learns from meeting summaries. A file without it takes the value of `reflect`.
- `reflectAgent` is `null` (or empty) for each chat's own agent, or an agent id to have only that agent's text read by it.
- `reflectModel` is `null` for the agent's cheap model (`haiku` for Claude Code, the default for the others), or a model id for the picked agent (ignored without one).
- `digestMinutes` (15 to 1,440, default 60) is how often the digest reads what is new.
- `learnFromScreen` (default `false`) also reads the text of new screen captures. It does not need `reflect`.
- Page merges and the one-time re-sort run while any of `reflect`, `learnFromMeetings` and `learnFromScreen` is on.
- `maxClaimsPerEntity` (10 to 200, default 30) is the page size above which the digest merges a page's oldest facts.
- `reflectMaxNotes` (1 to 20, default 8) caps the notes one pass saves.
- `reflectMaxInputChars` (2,000 to 200,000, default 24,000) is how much of a chat it reads.
- `reflectTimeoutSeconds` (30 to 1,800, default 180) is how long it waits for the agent.
- `recallBytesMe`, `recallBytesProject` and `recallBytesPeople` (500 to 50,000 bytes, defaults 4,000, 6,000 and 2,000) are how much of each goes into a chat's context.
- `autoRecall` (default `true`) automatically recalls the most relevant memory claims before each user chat turn and passes them to the agent as context for that turn.
- `autoRecallTokens` (0 to 2,000 tokens, default 400) caps how much recalled memory is injected per turn. `0` disables per-turn injection.
- `noteMaxLength` (40 to 2,000 characters, default 240) is the longest note.

See [Memory](/docs/memory/).
