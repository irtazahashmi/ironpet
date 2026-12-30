---
title: Privacy
description: What stays on your Mac, what is off by default, and every network request ironpet can make.
section: Basics
order: 3
---

ironpet runs on your Mac with your user's permissions. It has no account, no server of its own and no API keys of its own: chat goes through the sign-in your agents already have. This page summarises what it touches. The full list, with every file and every risk, is in [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md).

## What stays local

- **Your data lives in `~/.ironpet`.** Settings, saved chats, memory, the Inbox, automation state, notifications and meeting recordings are all in that folder. See [Your data](/docs/your-data/).
- **The local server listens on `127.0.0.1` only.** Every request must carry a random 256-bit token from `~/.ironpet/token`, or it is refused.
- **The About you answers stay on this Mac.** They are saved as facts on the "About me" memory page in `~/.ironpet/ironpet.db` when you confirm, are never sent anywhere by the onboarding step, and you can edit or delete them in Settings, Memory. Memory is later shared with the agent you chat with like any other fact, as described on the [Memory](/docs/memory/) page.
- **Nothing outside `~/.ironpet` changes until you confirm a step** in the onboarding window. After that, ironpet only writes the agent hook files you chose, the login item if you left it on, and Keychain items for tokens you save.
- **Hooks only report status.** They never block or fail your agents (one-second timeout, always succeed) and no longer approve anything. They report only agents you started yourself: a chat ironpet runs over ACP sets `IRONPET_ACP_RUN=1`, and the hook skips it.

## What goes to your agents

When you chat, ironpet sends your messages to the agent you picked, and from there to that agent's model provider, exactly as if you used the agent directly. Anything an agent reads through ironpet's tools (memory, screen captures when that is on, the Inbox, meeting summaries) also goes to that agent's provider.

**Memory learning is on by default.** Once an hour ironpet sends a chat's new messages back to the same agent that already had them, and each new meeting summary to the agent that wrote it, so it can save lasting facts as notes. No provider gets text it didn't already have, but each pass spends that agent's quota. Turn chats off with Settings → Memory → **Learn from chats** and meetings off with **Learn from meetings**.

## Approvals depend on the agent

The agent decides when to ask for permission. Approvals are ACP `session/request_permission` requests from the agent. ironpet shows a card for every request it receives, with exactly the options the agent offered, and answers none of them itself. It cannot force an agent to ask: an agent that runs a tool without asking, because of its own settings, an allow-list or a "never ask" mode, does so without a card. Check each agent's own permission settings before you rely on the cards.

## Off by default

| Feature | Turn on |
| --- | --- |
| GitHub PR and CI alerts | Ask your agent in Automations |
| Sentry alerts | `./scripts/configure_sentry.sh` |
| Share MCP sign-ins across folders | Right-click → Integrations (shows a warning first) |
| Remote API for the iPhone and other Macs | Settings → Devices |
| Voice notes | Settings → Voice |
| Spoken messages (<kbd>⌃⇧V</kbd>) | Come with voice notes; change or clear the shortcut in Settings → Voice → Talk to the chat |
| Reading replies aloud | Voice mode. Only replies to a message you said are read, so it needs voice notes too. The speaker button reads one reply on request |
| Meeting transcripts | Settings → Meetings |
| Suggest recording room meetings | Settings → Meetings (asks for Calendar access) |
| Agents read and add Calendar events | Settings → Connect apps → This Mac → Calendar (asks for Calendar access) |
| Agents read, add and finish Reminders | Settings → Connect apps → This Mac → Reminders (asks for Reminders access) |
| Inbox scan | Settings → Inbox |
| Learn from the screen | Settings → Memory |
| Screen capture | Settings → Screen |
| Desktop control | Settings → Screen |
| Agents of a server on another computer read and add Calendar events and Reminders on this computer (the desktop app on macOS) | Settings → Permissions → Calendar and Reminders (asks for Calendar and Reminders access) |
| Telegram | Settings → Integrations |
| Also show macOS notifications | Right-click your pet |

In desktop mode the microphone stays open, with no idle timeout, from the desktop shortcut until you press it again, press Esc twice or click Off. It closes during a call, a meeting recording or a locked screen, and when voice mode starts. Speech is transcribed on this Mac.

With a feature off, its permission is never requested. For example, with voice notes off the microphone is never opened and nothing is sent.

## Network requests ironpet makes

ironpet sends nothing anywhere on its own, except:

- **Update checks.** A release build checks GitHub once a day for a newer release and downloads it in the background. The request carries only a User-Agent with the app and updater versions, no identifier. Both can be turned off in Settings → General → Updates. A build from `install.sh` never checks.
- **A one-time Bun download**, only if you pick Claude Code, Codex or Pi without Node 22 on your `PATH` and click **Download Bun**. The file comes from GitHub and is unpacked only if its checksum matches.
- **GitHub and Sentry polling**, only if you turn those alerts on.
- **Voice notes, spoken messages, spoken replies and meeting transcripts**, only if you turn them on or press a reply's speaker button. With **This Mac** chosen in Settings → Voice, audio and reply text stay on the Mac. With **A speech server**, they go to the transcription and speech server you choose (which can be a server on your own Mac), and voice transcription requests also include a `prompt` field with up to 200 terms from your word list and Memory names to improve spelling.
- **Speaker recognition models.** Turning on speaker recognition downloads about 21 MB of models from Hugging Face once.
- **The desktop agent**, only with desktop control and voice notes on. Each request sends what you said, the front window's text (redacted) and sometimes a screenshot of it to Anthropic, with the built-in agent's key.
  When the model calls `read_text`, up to 12,000 characters of the text of one field, redacted, go to Anthropic in that call. They stay out of the log and out of the earlier requests that are kept.
  It also sends up to 5 earlier requests from the last 10 minutes: your words, a short line per action and the answer, with no screen text or screenshot. They are kept in memory only, never on disk, and are gone after 10 minutes without a request, when ironpet quits, or on **New desktop conversation** in the pet's menu. The log keeps only how many were sent.
  When the model calls `hand_over`, your words go to your main chat agent exactly as you said them, with the app and window title of the window in front. When the request needs it, the selected text of that window or a picture of that window goes too. Nothing goes from an app on the exclusion list, a password manager, a private browser window, a page on a denied host or a browser window whose address cannot be read, and never from a password field. Secrets in the title or the selection are redacted like the rest of the screen text. The chat sends them to the model you picked for it and keeps them in its saved thread. Logs hold counts and reasons, not your words, titles or text.
  A voice rule that you ask to keep is saved in `~/.ironpet/desktop-triggers.json` with the phrase, the control's name and the app, and nothing that was heard. A rule that lasts only for the session stays in memory. A phrase that fires a rule is not sent to the model.
  When the model calls `ask_main_agent`, only the question it wrote goes to your main chat agent, which sends it to the model you picked for the chat. No screenshot, window text or field content goes with it. The question and the answer stay in the chat's saved thread, marked as coming from the desktop agent. The desktop agent keeps the question and the first 120 characters of the answer in memory only.
- **The price list**, only after a desktop agent request on the Anthropic or OpenAI API, at most once a day. ironpet downloads `https://models.dev/api.json` (about 7 MB) with a plain GET: no query, no cookies, no model name, usage or identifier, only `If-None-Match` after the first download so an unchanged list is not sent again. It keeps the prices of Anthropic and OpenAI models on disk (`~/.ironpet/desktop-prices.json`) to estimate the cost shown in Settings → Usage, and uses the saved list when offline.
- **Telegram**, only if you turn it on. ironpet long-polls Telegram's Bot API for your own bot, so messages to and from it pass through Telegram's servers.
- **The remote API**, only if you turn it on. It opens a listener on the network address you pick, for your paired phone. On public Wi-Fi, keep it off.

## Screen capture and desktop control

Both are off by default. Screen capture reads the text of the window you're using through Accessibility, redacts secrets with pattern rules, and stores it in `~/.ironpet/ironpet.db` for 30 days. Password fields, password managers, private browser windows and the lock screen are never captured. Redaction is pattern based, so a secret in a form the rules don't know can pass through. See [Screen help](/docs/screen/). With the desktop app on a Mac paired to a server on another computer, one more switch, off by default, sends the text of this Mac's windows to that server over the paired, pinned connection. The same rules apply there, and password fields, password managers, private browser windows and the apps you exclude are left out before anything is sent.

When the desktop agent captures a picture of an element, a window or a region (`capture`), the picture goes on your clipboard and into a temporary file at `ironpet-captures/capture-<date>-<label>.png` in your Mac's temporary folder (the folder `NSTemporaryDirectory()` names). Your earlier clipboard contents come back when the request ends. The file stays after the request so the agent can attach it. It is deleted when you start a new desktop conversation, when the next request starts after the conversation expired (10 minutes), when desktop mode turns off, and when ironpet quits or launches. Password fields in the picture are painted black. A recording (`capture` with `seconds`) is a silent `.mp4` in the same folder with the same rules, and the clipboard holds its file instead of a picture. It stops and deletes its file when capture is paused, the screen locks, or a private or excluded window or a password field comes into view. A copy scaled to 800 pixels on the long edge goes to the model provider, like a screenshot. For a recording that copy is the first frame only; the video stays on your Mac. Nothing is captured while capture is paused, the screen is locked, or from an excluded app, a password manager or a private browser window.

On Windows and Linux the desktop app can read the windows of its own computer for a server on another computer, or for a server on the same computer, when you turn on **Keep screen history of this computer** (or the server's Screen capture switch). It reads through UI Automation on Windows and AT-SPI on Linux, which ask for no permission, so the switch is the only thing that allows it. It leaves out password fields, password managers, system security prompts, private browser windows and the lock screen, applies the same lists as the Mac, and sends only text and active time (the app, the window title and the address) to your own server. On Windows, with the server's screenshot fallback on, one picture of a window that gives no text is read on this computer and dropped at once. See [Screen help](/docs/screen/#screen-history-of-a-computer-with-a-server-elsewhere).

## Permissions

Settings → Permissions lists every macOS permission ironpet can use, says what it is for, and shows whether it is allowed, not allowed, not asked yet, or blocked by an administrator. The permissions are Accessibility, Screen Recording, Microphone, Input Monitoring, Notifications, Calendars, Reminders and, when iTerm2 is installed, Automation for iTerm2. ironpet does not ask for any of them until you press **Allow** or turn on a feature that needs one.

Allow shows the macOS prompt when macOS will still show it. Once you have refused, or when macOS never says "refused" (Accessibility, Screen Recording and Input Monitoring), Allow opens the matching pane in System Settings. After you change a setting there and switch back to ironpet, the row updates without a restart. Automation shows "Checked when iTerm2 is open" while iTerm2 is not running, because macOS cannot answer for an app that is closed.

## Where data and keys live on each system

| System | Data folder | Saved keys |
| --- | --- | --- |
| macOS, IronPet Mac app | `~/.ironpet` | Keychain item `ironpet`, account `secrets` |
| macOS, IronPet Desktop | `~/.ironpet` (the same folder after the [switch](/docs/switch-from-the-mac-app/)) | The server's own Keychain item `ai.ironpet.server`, filled once from the old item |
| Linux | `~/.ironpet` | A file readable by your user only |
| Windows | `%LOCALAPPDATA%\IronPet` | Encrypted with DPAPI for your account |

With IronPet Desktop paired to a server on another computer, the chats and notes are on that computer, and this one keeps only the pairing and the app's settings. The first-run window says which case applies.

## What macOS asks for in IronPet Desktop

The desktop app is another app than the IronPet Mac app, so macOS asks again for each permission, once, under the name IronPet Desktop. A grant given to the old app does not carry over.

| For | Who asks | What you see |
| --- | --- | --- |
| Saved keys at the take-over | IronPetHost, the server inside the app | A Keychain dialog and your login password. Click Allow. One prompt, plus one for each old key item the Mac app had not yet moved |
| Voice, wake word, dictation, meetings, desktop agent | IronPet Desktop | Microphone |
| Meeting call audio, screen history, screen tools, Ask about front window and Ask about a region | IronPet Desktop | Screen & System Audio Recording, then a switch in System Settings. macOS asks again about once a month, as it does for the Mac app |
| Dictation insertion, desktop control, screen text, reply drafts | IronPet Desktop | Accessibility, a switch in System Settings. On Windows no permission, and a reply draft sends the window text to the server you chose, and the text of one picture of the window when UI Automation gives little text. The server keeps the name of the computer with a draft it will pair with a sent message |
| The Fn dictation key and global shortcuts | IronPet Desktop | Input Monitoring, a switch in System Settings |
| Calendar and Reminders for agents | IronPet Desktop | Calendars and Reminders, two prompts |
| Bubbles and alerts | IronPet Desktop | Notifications |
| Focusing an agent's terminal | IronPet Desktop | Automation, once per terminal app |
| Phones on your network | IronPet Desktop | Local Network. With the firewall on, a second prompt names `ironpet-front` |
| Agent commands that read Desktop, Documents or Downloads | IronPet Desktop | A folder prompt, up to three. Full Disk Access only if you turn it on |
| Open at login | IronPet Desktop | A "Background Items Added" notice, not a question |

A feature you leave off never asks.

## Website analytics

The Mac and iPhone apps send zero analytics. The `ironpet.ai` website records lightweight, cookieless usage events (page path, download and link clicks, interactive demo clicks, referrer hostname, coarse OS/device bucket, and a random per-tab session ID that clears when you close the tab) in a first-party Supabase database so we can see which pages help and how many people download the app. No cookies, IP addresses, or third-party ad trackers are used.

## Reporting a vulnerability

Use GitHub's **Report a vulnerability** button on the repository's Security tab instead of a public issue.
