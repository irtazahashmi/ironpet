---
title: Getting started
description: Download ironpet, finish the 2-minute welcome setup, and try your first few things.
section: Basics
order: 1
---

ironpet is a personal assistant that lives on your Mac. A small pet (Ghost by default) floats beside your windows, remembers people and context, keeps one Inbox for follow-ups, and opens a chat whenever you click it.

Here is everything you need to go from download to your first conversation in about two minutes.

## What you need

- **A Mac running macOS 14 (Sonoma) or later.** The ready-to-run download is built for Apple silicon Macs (M1 and newer). Have an Intel Mac? See [Build from source](#other-ways-to-install) below.
- **One AI account or coding agent** — either a coding agent already on your Mac (Claude Code, Cursor, Codex, Gemini CLI, OpenCode), a **Claude subscription** (such as Claude Desktop on Pro, Max or Team — ironpet can download Claude Code and sign you in through your browser with no API key), or an API key for the built-in agent. You never create an ironpet account.

<details>
<summary>Technical note: how ironpet talks to your AI tool</summary>

ironpet connects to supported agent CLIs over the [Agent Client Protocol](https://agentclientprotocol.com) (ACP). `cursor-agent`, `gemini`, `opencode` and other ACP CLIs run directly; `claude`, `codex` and `pi` run through lightweight adapters bundled inside the app (which use Node 22 or newer on your `PATH`, or offer a one-time Bun download after asking you).

</details>

## Set up in 3 steps

### 1. Download and open ironpet

Grab the latest release from the [Download](/download/) page (or [GitHub Releases](https://github.com/irtazahashmi/ironpet/releases)), open the `.dmg` file, and drag **IronPet** into your **Applications** folder. Then open it like any other Mac app.

IronPet Desktop (the desktop app for Windows, Linux and the Mac) asks on its first start where IronPet runs: on this computer, or on a server it finds on your network. [Choose where IronPet runs](/docs/windows/#choose-where-ironpet-runs) explains both. On a Mac, macOS asks once whether the app may find devices on your local network. Allow it so the app can find your server.

Already use the IronPet Mac app and want IronPet Desktop with the same data? See [Switch from the Mac app](/docs/switch-from-the-mac-app/).

### 2. Choose what your pet may do

On first launch, a short welcome window lets you pick what to turn on:

- **Break reminders** — gentle water, stretch and eye breaks counted only while you're at the keyboard.
- **Launch at login** — start your pet automatically when your Mac starts.
- **Track coding agents** — watch sessions in Cursor, Claude Code, Codex and other coding tools (turn this off if you don't use coding agents).
- **GitHub alerts** — optional PR and CI alerts if you use the `gh` CLI.

Nothing outside ironpet's own folder changes until you click **Start**, and you can change every toggle later in **Settings** (<kbd>⌘,</kbd>).

### 3. Try your first three things

Once Ghost appears on your desktop:

1. **Click Ghost** (or press <kbd>⌥⌘G</kbd>) and say something simple — *"Remember that Maya leads the Q3 launch and prefers short bullet updates."* Your pet will save that to [Memory](/docs/memory/).
2. **Ask about what's on your screen** by pressing <kbd>⇧⌥⌘G</kbd> while looking at an email, document or spreadsheet — no copy-pasting needed.
3. **Drag Ghost anywhere on your screen.** He stays right where you leave him, and speaks in quiet bubbles beside himself instead of filling up macOS Notification Center.

## Permissions macOS may ask for

ironpet never asks for permissions all at once — macOS only prompts when you turn on or use a feature that needs it:

| Feature | macOS permission | Off by default? |
| --- | --- | --- |
| Asking about a window or screenshot | Screen Recording | Asked on first screenshot |
| Voice notes & dictation | Microphone | Yes — off until enabled |
| Recording calls & meetings | Microphone + Screen & System Audio | Yes — off until enabled |
| Suggesting room recordings from your calendar | Calendar | Yes — off until enabled |
| Screen context & operating Mac apps | Accessibility | Yes — off until enabled |
| Opening a URL in the current browser tab | Automation → your browser | Only when desktop control uses it |
| macOS Notification Center alerts | Notifications | Yes — bubbles are used instead |
| Jumping to an iTerm2 tab | Automation → iTerm2 | Only if you use iTerm2 |
| Using the `Fn` key for dictation | Input Monitoring | Only if you pick `Fn` as shortcut |

For the full breakdown of what stays on your Mac, see [Privacy](/docs/privacy/).

## Bubbles and notifications

By default, your pet speaks in compact bubbles beside itself instead of macOS notifications. Approval cards stay until you answer, break reminders stay for 3 minutes, and casual updates fade after 15–45 seconds (pausing whenever your pointer is over them).

If you also want standard macOS notifications, right-click your pet and turn on **Also show macOS notifications**, then set IronPet's style to **Alerts** in **System Settings → Notifications** so Allow / Deny buttons stay visible. See [Notifications](/docs/notifications/).

## Other ways to install

<details>
<summary>Install with Homebrew (Apple silicon)</summary>

Homebrew installs the same notarized Mac app:

```bash
brew install --cask irtazahashmi/ironpet/ironpet
```

To uninstall later, run `brew uninstall --cask ironpet` (add `--zap` to remove preferences too). See the [Homebrew tap](https://github.com/irtazahashmi/homebrew-ironpet) for details.

</details>

<details>
<summary>Build from source (Intel Macs or contributors)</summary>

Building from source requires Xcode command line tools (Swift 5.10 or newer — on macOS 27 SDK, select full Xcode with `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`), [Bun](https://bun.sh), and npm.

```bash
git clone https://github.com/irtazahashmi/ironpet.git
cd ironpet
./scripts/install.sh
```

`install.sh` checks requirements, builds and installs `/Applications/IronPet.app`, creates a local `ironpet-dev` signing identity so macOS preserves permissions across rebuilds, and launches the app. Run it again anytime to update.

</details>

<details>
<summary>Verify checksums, unsigned builds, or switching from source</summary>

- **Verify your DMG download:** Every release includes a `.sha256` file beside the DMG on GitHub:
  ```bash
  shasum -a 256 -c IronPet-<version>.dmg.sha256
  ```
- **Unsigned preview builds (`-unsigned`):** Try opening IronPet once, then click **Open Anyway** in **System Settings → Privacy & Security** (on macOS 14, right-click IronPet → **Open**), or run `xattr -dr com.apple.quarantine /Applications/IronPet.app`.
- **Switching from a source build to a release DMG:** Because macOS ties permissions to an app's code signature, a release build asks for Screen Recording, Accessibility, Automation and Microphone once again. If an old IronPet entry stays ticked under Accessibility without working, remove it and re-add IronPet.

</details>

## Guided onboarding

On first launch one onboarding window opens. Your pet greets you and walks through the setup steps one at a time. A step indicator on top names the current step (for example "Voice · 4 of 9"). Back returns to the previous step with your answers kept, and every step after Agent has a Skip. At the end a ready screen lists what you set up and, for each step you skipped, a **Set up in Settings** link that opens the matching Settings page. It also shows the shortcut that opens the chat from anywhere.

- **Agent & models.** Before the Agent step shows, ironpet looks for Claude Code, Codex, Gemini CLI, Cursor and the other ACP agents on this Mac. The ones it finds come first, with the first one selected, and the pet names the one it will use. The built-in agent follows them, marked "Only if you have nothing else" (with none found, it starts selected, downloads when chosen, and asks for a model provider and API key). The next screen offers model pickers for chat and meeting summaries, or "Use the agent's default for both".
- **Pet.** Shows the six built-in pets and any sheet in `~/.ironpet/pets`, each playing its animation. **Create your own** takes a sentence such as "a red fox with a scarf" and draws the pet in the background while onboarding continues.
- **Apps.** Lets you sign up or sign in with Composio and connect Gmail, Google Calendar, Slack, Notion, Outlook and GitHub. You can skip and connect apps later in Settings.
- **Voice.** Offers **On this Mac** (downloads ~500 MB speech-to-text and ~110 MB text-to-speech models once, then needs no network) or **Use an API** (any OpenAI-compatible speech API, key stored in the Keychain), or **Skip voice**.
- **Screen.** Explains local redacted screen capture (30-day retention by default, password managers excluded), lets you opt in to **Remember my screen** and **Also read text from images**, and walks through Accessibility / Screen Recording permissions only if you opt in.
- **Open at login.** One switch, "Open IronPet when I log in", on by default. Continue registers IronPet as a login item when the switch is on and registers nothing when it is off. If macOS refuses (it only allows this for the app installed in Applications), the step shows the error and an **Open Login Items settings** button; Continue again moves on. Settings, General, Launch at login shows the real state and changes it later.
- **About you.** Five short questions with chips and a free-text box. Confirming saves your answers to the "About me" page in local Memory and sets nudge preferences and work hours; skipping saves nothing.

**Not now** on the welcome screen closes the window and starts ironpet with defaults. If you quit halfway, ironpet resumes at the step you left. Nothing outside `~/.ironpet` changes until you confirm a step, and you can change every choice later in **Settings** (<kbd>⌘,</kbd>).

<details>
<summary>Developer add-ons (coding-agent hooks, MCP servers, GitHub & Sentry alerts)</summary>

- **Coding-agent hooks:** When **Track coding agents** is enabled, ironpet merges a non-blocking hook into configs like `~/.cursor/hooks.json` and `~/.claude/settings.json`, saving a `*.ironpet-backup` copy next to each file. Codex also asks you to trust the hooks once in its `/hooks` screen.
- **MCP servers:** Your pet's chat can use the MCP servers in `~/.cursor/mcp.json`. To share sign-ins across folders, turn on right-click → **Integrations** → **Share MCP sign-ins across folders**. See [Chat](/docs/chat/#mcp-servers).
- **GitHub alerts:** Needs the `gh` CLI signed in. Ask your pet under **Automations → New automation…**. See [Alerts](/docs/alerts/#github-alerts).
- **Sentry alerts:** Run `./scripts/configure_sentry.sh` from a clone of the repository. See [Alerts](/docs/alerts/#sentry-alerts).

</details>

## Next steps

- [Using ironpet](/docs/using-ironpet/) — everyday shortcuts, the sidebar, and handy tricks.
- [Memory](/docs/memory/) — how your pet remembers people and projects on your Mac.
- [Inbox](/docs/inbox/) & [Meetings](/docs/meetings/) — turn calls and watchers into one clean list.
- [iPhone](/docs/iphone/) & [Voice](/docs/voice/) — talk hands-free and take your pet away from your desk.
- [Privacy](/docs/privacy/) — everything that stays local and what stays off by default.
