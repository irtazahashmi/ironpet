---
title: Your data
description: What ironpet keeps in ~/.ironpet, and what each file and folder holds.
section: Reference
order: 18
---

ironpet keeps everything in one folder, `~/.ironpet/`. Delete the folder to erase all of it, or see [Uninstall](/docs/uninstall/) to remove ironpet completely.

## What's in `~/.ironpet`

| Path | Contents |
| --- | --- |
| `config.json` | Your settings. See [Configuration](/docs/configuration/) |
| `automations.json` | Reminder, watcher and scheduled job definitions |
| `ironpet.db` | Memory pages and claims, memory's search index over chats, meetings and notes, and the memory change log (the `memory_*` tables; see [Memory](/docs/memory/)). Also Inbox items, automation state and logs, notifications, usage, background jobs (the `jobs` table), screen captures and the active-time ledger when that feature is on, weekly reviews, journal entries (`journal_entry`, one row per day), remote devices, and the activity log behind the welcome back summary (`activity_events`): what ironpet announced, with an agent's one-line summary or waiting request but never your prompt. A change log (the `sync_*` tables) keeps every change to the Inbox, notifications, the agents list, memory, chats, meetings (their title, transcript and summary, never the audio), the text of screen captures, automations and their runs, and dashboards (their manifest, script and stored data, never your approvals), plus each device's name and the chat it has open, for sync between your paired devices. Meetings and screen text are not sent to other devices yet. A change you make by editing `automations.json` or a dashboard's files is recorded as yours. The change log goes only to your paired devices, directly or through the devices in between, and is not pruned yet, except that capture text leaves it with the captures. [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md) lists the exact fields |
| `threads/` | Saved chats (a `<id>.d` folder for each chat, with its title and settings in `header.json` and its messages in files of 50. A chat saved by an older version is one `<id>.json` file until you open it), and the transcript of each background job. With paired devices, also the chats synced from them, each marked with the device that runs it (see [Chats from your other devices](/docs/chat/#chats-from-your-other-devices)). Screenshots of those chats stay on their device |
| `screenshots/` | Screen captures you attached to chats; `attachments/` for files you attached (and large pastes as `pasted-text.txt`) |
| `meetings/` | One folder per meeting: WAV chunks, `transcript.md`, `summary.md`, plus `title.txt` and `suggestions.json` when used |
| `writing-style.json` | Your writing rules for reply drafts: each rule's text, its app or website (or all apps), where it came from, and whether it is on. Also the scope and text of rules you deleted, so ironpet does not learn them again. Stays on this Mac |
| `word-list.json.imported` | The voice word list of an older version. The first start of this version reads it into the database (the `word_terms` table, synced to your paired devices) and renames it. Nothing reads it again |
| `memory-export/` | Markdown copies of the memory pages, written by Settings → Memory → Export to Markdown; nothing reads them back |
| `memory/` | Notes from earlier versions, read once into the database and not read again |
| `prompts/` | The prompts your pet sends to agents on its own: `<id>.md` is the text in use, `.defaults/` the default each one was made from. Edit them in Settings → Prompts; see [SPEC.md](https://github.com/irtazahashmi/ironpet/blob/main/SPEC.md#prompts) |
| `dashboards/` | One folder per dashboard (`manifest.json`, `main.js`, `storage.json`) and `approvals.json`, which holds what you approved for each |
| `telegram/files/` | Files and voice downloads from Telegram chats |
| `remote/` | Remote API identity key and files a paired phone uploaded |
| `scratch/` | Working folder for chats with no project; `scratch/memory/` for the learning pass and `scratch/journal/` for the journal |
| `runtime/` | Bun, only if you allowed the download |
| `agents/claude/` | Managed Claude Code binary, only if you downloaded it: the verified native executable (`claude`), its release version (`version`), and last update check (`checked`). Never holds credentials |
| `agents/builtin/` | The built-in agent, only if you downloaded it: the unpacked Pi release (`pi/`), its settings (`config*/`), its sessions (`sessions/`) and the release it came from (`version`). Never holds an API key |
| `backgrounds/` | Custom chat background images |
| `pets/` | Your pet library: every valid sprite sheet here shows in Settings → General → Pets. See [Pets](/docs/pets/#your-own-pets) |
| `pet/spritesheet.png` | Optional custom pet art (overrides the bundled Ghost when `pet.sprite` is unset) |
| `bin/ironpet-hook`, `port`, `token` | Hook bridge and local server credentials |

## How long things are kept

- **Notifications**: 90 days.
- **Screen captures, active time and weekly reviews**: 30 days by default (`screenCapture.retentionDays`).
- **Reply draft runs** (prompt, the agent's answer, outcome, app and time; Settings → Writing style → Recent drafts): the latest 50, and no longer than screen captures. They are in the screen capture database and are kept only with screen capture on.
- **Journal entries**: 365 days by default (`journal.retentionDays`).
- **Automation logs**: 14 days by default (`automations.logRetentionDays`).
- **Background jobs**: 30 days after they end (`jobs.retentionDays`).
- **The activity log** behind the welcome back summary: 30 days. It records what ironpet announced, with an agent's one-line summary or waiting request, but never your prompt. It's kept whether or not the summary is on, read only on this Mac, and never sent anywhere.
- **Meeting recordings**: until you delete them.

## Outside `~/.ironpet`

- **Agent configs**, only for the agents you chose to watch, with the originals backed up as `*.ironpet-backup`. See [Agents](/docs/agents/#how-watching-works).
- **Keychain items** for tokens and keys you save: `ironpet.sentry`, `ironpet.telegram`, `ironpet.api-keys` (one item per saved API key; `ironpet.voice`, `ironpet.builtin-agent` and an API key in `ironpet.composio` from earlier versions move into it), `ironpet.composio` for a Composio sign-in, `ironpet.voiceprints` for speaker recognition, `ironpet.sync-peer` with one token per paired Mac (both Macs of a pair keep one for the other), and `ironpet.sync-peer.forget` with the requests to forget this Mac that a removed Mac has not answered yet.
- **Voiceprints**, when speaker recognition is on, encrypted in `~/Library/Application Support/IronPet/voices.enc`. They sync to your paired devices and nowhere else. The sync log in `ironpet.db` holds each one only encrypted under the same Keychain key.
- **The login item**, if you left Launch at login on.
- **App preferences** (`dev.ironpet.app`), which hold the chat that was open when the app quit, your unsent draft, and the mode you picked for each agent.

[SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md) lists every file and field in detail.
