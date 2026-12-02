---
title: Getting started
description: Install ironpet, run it the first time, and grant the permissions it asks for.
section: Basics
order: 1
---

ironpet is a personal assistant that lives on your device. It puts a pet on your desktop (the default is Ghost, a small direwolf in a Night's Watch cloak) that remembers, keeps an inbox, and can watch your coding agents, ask before they run commands, and open a chat when you click it. This page covers what you need, how to install it, and what happens on first launch.

## Requirements

- macOS 14 or later, on Apple Silicon or Intel.
- At least one supported AI assistant installed and signed in, such as Cursor, Claude Code, Codex, Gemini CLI or OpenCode. ironpet uses your existing sign-in, so there is no extra account or API key to set up.
  - **Technical note:** ironpet talks to agent CLIs over the [Agent Client Protocol](https://agentclientprotocol.com) (ACP). `cursor-agent`, `gemini`, `opencode` and other ACP CLIs run directly; `claude`, `codex` and `pi` run through small adapters bundled in the app (which use Node 22 or newer on your `PATH`, or offer a one-time Bun download after asking).
- Optional: iTerm2 and [Wispr Flow](https://wisprflow.ai).

To build from source you also need:

- Xcode command line tools (Swift 5.10 or newer). With the macOS 27 SDK, use full Xcode instead, selected with `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`, because SwiftUI's macros ship only with Xcode.
- [Bun](https://bun.sh) and npm, which bundle the chat adapters.

## Install

There are three ways to install ironpet. The download and Homebrew builds are for Apple Silicon only (the release notes say so). On an Intel Mac, build from source.

### Download the DMG (Apple Silicon)

Download `IronPet-<version>.dmg` from the [Releases](https://github.com/irtazahashmi/ironpet/releases) page, open it and drag IronPet to Applications. The download needs the same [requirements](#requirements) as a source build, except Bun, npm and the command line tools. You can check the download against its checksum file:

```bash
shasum -a 256 -c IronPet-<version>.dmg.sha256
```

A build named `-unsigned` is not signed by a developer, so macOS blocks its first launch. On macOS 15 or later, try to open it once, then click **Open Anyway** in System Settings → Privacy & Security. On macOS 14, right-click IronPet and choose Open. You can also run:

```bash
xattr -dr com.apple.quarantine /Applications/IronPet.app
```

### Homebrew (Apple Silicon)

Homebrew installs the same notarized release:

```bash
brew install --cask irtazahashmi/ironpet/ironpet
```

To uninstall, run `brew uninstall --cask ironpet`, or add `--zap` to delete its preferences too. See the [tap](https://github.com/irtazahashmi/homebrew-ironpet) for details.

### Build from source (Apple Silicon or Intel)

```bash
git clone https://github.com/irtazahashmi/ironpet.git
cd ironpet
./scripts/install.sh
```

`install.sh` checks the requirements and tells you how to fix anything that's missing. It builds the app, installs it to `/Applications/IronPet.app` and starts it. The first time, it also creates a local self-signed `ironpet-dev` code signing identity so macOS keeps Screen Recording and Automation permissions across rebuilds. macOS may ask for your login password to trust it. Run the script again any time to update.

### Switching from a source build to a release build

macOS ties Screen Recording, Accessibility, Automation and Microphone permissions to the app's signature. If you used `install.sh` before, a release build asks for them again once. macOS may also ask for your login password once so the new build can read its Keychain items. An old IronPet entry under Accessibility may show as ticked but not work: remove it and add IronPet again.

## First launch

On first launch one onboarding window opens. Your pet greets you and walks through the setup steps one at a time. A step indicator on top names the current step (for example "Voice · 4 of 8"). Back returns to the previous step with your answers kept, and every step after Agent has a Skip. At the end a ready screen lists what you set up and, for each step you skipped, a **Set up in Settings** link that opens the matching Settings page. It also shows the shortcut that opens the chat from anywhere.

The Apps step lets you sign up or sign in with Composio and connect Gmail, Google Calendar, Slack, Notion, Outlook and GitHub. The app tiles and Continue stay off until you sign in. Composio stores the connections, and you can skip the step and connect apps later in Settings.

The Voice step offers two cards. **On this Mac** downloads two models, speech-to-text (about 500 MB) and text-to-speech (about 110 MB), and then needs no network. Picking it and pressing **Download and continue** starts both downloads and shows a progress row for each. **Try my voice** plays a sample once both are done. You can press **Continue** while they run: the download goes on in the background and the ready screen shows its state ("On this Mac · downloading 67%", then "ready"). **Not now** stops the download and skips the step. **Use an API** takes the base URL and key of any OpenAI-compatible speech API. ironpet sends it one second of a quiet tone to check both, shows the error in the card if the API refuses, and saves nothing until it accepts. The key goes in the Keychain. Audio then goes to that provider. **Skip voice** leaves voice off, and the ready screen shows **Set up in Settings** for it. Choosing either card turns on voice notes, as in Settings, Voice.

**Screen.** The pet asks whether to remember what is on your screen and explains it: ironpet reads the text of the window you are using, keeps it redacted in a database on this Mac, deletes it after the retention period (30 days by default), and never reads password managers. You can turn on **Remember my screen**, turn on **Also read text from images** (needs Screen Recording, and the image is never saved), pick the retention period and add apps to exclude. The retention period and excluded apps are saved as you change them, so Settings → Screen shows the same values. Turning it on opens the Accessibility page in System Settings, waits until you switch IronPet on, shows a check, and then does the same for Screen Recording if you chose image reading. Screen memory is switched on only after those permissions are granted. Skip leaves it off and asks macOS for nothing.

The **About you** step is a short chat with five questions: what fills most of your days, when you usually work, how you want to be nudged, what you would love taken off your plate, and what you keep forgetting or dropping. Each has chips and a "Something else" box for your own words. The pet then sums up in three or four lines what it will do. **Sounds good** (or Continue) saves your answers to the "About me" page of ironpet's memory on this Mac, and sets how the pet speaks up and your work hours (see [Configuration](/docs/configuration/#reminders-and-automations)). **Change something** reopens one answer. **Skip questions** (or Not now on the summary) saves nothing and changes no setting. You can edit or delete the answers later in Settings, Memory. They never leave the Mac.

**Not now** on the welcome screen closes the window and starts ironpet with the defaults. If you quit halfway, ironpet resumes at the step you left. A Mac that already has a `~/.ironpet/config.json`, such as one copied from another Mac, never shows the window.

### Agent step

Before the Agent step shows, ironpet looks for Claude Code, Codex, Gemini CLI, Cursor and the other ACP agents on this Mac. The ones it finds come first, with the first one selected, and the pet names the one it will use. The built-in agent follows them, marked "Only if you have nothing else". Agents that are not installed are greyed out. With none found, the built-in agent is the only active choice and starts selected. Choosing it downloads it, then asks for a model provider and an API key.

The next screen has two model pickers filled from the chosen agent's own model list: one for chat, and one for meeting summaries. "Use the agent's default for both" leaves both on the agent's default. If ironpet cannot read the list, both pickers offer only Default and the list fills in after your first chat. The choices are saved as the chat agent and model, and as `meetings.summaryAgent` and `meetings.summaryModel`, the same settings Settings shows.

Nothing outside `~/.ironpet` changes until you confirm a step, and you can change every choice later in Settings.

### The pet step

The pet step shows the six built-in pets and any sheet in `~/.ironpet/pets`, each playing its animation. Click one to make it your pet: it changes on the desktop and as the avatar in the rest of the window and in chat. **Create your own** takes a sentence such as "a red fox with a scarf". When you press **Continue**, your current agent draws the pet in the background and onboarding carries on without waiting. You keep the pet you picked (Ghost if you picked none). When the sheet is saved, a bubble tells you and the new pet takes over. If drawing fails, a bubble gives the reason and your current pet stays. The ready screen shows the new pet's name once it exists.

## Optional setup

- **MCP servers.** Your pet's chat can use the MCP servers you have in Cursor (`~/.cursor/mcp.json`). To sign in to them once instead of in every project, turn on right-click → Integrations → **Share MCP sign-ins across folders**. See [Chat](/docs/chat/#mcp-servers).
- **GitHub alerts.** Ask your agent for them under ironpet window → Automations → **New automation…**. They need the `gh` CLI, signed in. See [Alerts](/docs/alerts/#github-alerts).
- **Sentry alerts.** Run `./scripts/configure_sentry.sh` from the repository. See [Alerts](/docs/alerts/#sentry-alerts).

## Bubbles and macOS notifications

Your pet speaks in bubbles beside it instead of macOS notifications. Approvals stay until you answer, reminders stay for 3 minutes, and everything else fades after 15 to 45 seconds, but not while the pointer is over them.

To get macOS notifications as well, turn on right-click → **Also show macOS notifications**. Then set ironpet's notification style to **Alerts** in System Settings → Notifications, so the Allow and Deny buttons stay on screen. See [Notifications](/docs/notifications/).

## Permissions

macOS asks for these permissions as you use the features, not all at once:

| Permission | Needed for |
| --- | --- |
| Notifications | Only with **Also show macOS notifications** on |
| Automation → iTerm2 | Jumping to the right iTerm tab, reading its folder |
| Screen Recording | Screenshots, and telling Cursor windows apart when several are open |
| Accessibility | Screen capture and desktop control (both off by default). Also used, when already allowed, to attach the frontmost app's text selection when you open chat |
| Microphone | Voice notes, spoken messages, the wake word and meeting transcripts (each off by default) |
| Input Monitoring | Only when you choose Fn as the dictation shortcut. ironpet listens for Fn and never blocks it |
| Screen & System Audio Recording | The other party's audio in a meeting transcript (off by default) |

## Next steps

- [Using ironpet](/docs/using-ironpet/) lists the shortcuts and the main actions.
- [Agents](/docs/agents/) explains what your pet shows while your agents work.
- [Chat](/docs/chat/) covers talking to an agent through your pet.
- [Alerts](/docs/alerts/) sets up PR, CI and Sentry alerts.
- [Privacy](/docs/privacy/) explains what stays on your Mac.
