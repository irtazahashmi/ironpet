<p align="center"><img src="Resources/icon-1024.png" width="128" alt="Ghost, the ironpet app icon"></p>

<h1 align="center">ironpet</h1>

<p align="center"><strong>Your personal superhero, on your Mac and in your pocket.</strong></p>

<p align="center">
  <a href="https://ironpet.ai/download/"><img src="docs/readme/download-for-mac.png" height="40" alt="Download ironpet for macOS"></a>
  &nbsp;
  <a href="https://apps.apple.com/us/app/ironpet/id6837698861"><img src="web/public/app-store-badge.svg" height="40" alt="Download ironpet for iPhone on the App Store"></a>
</p>

<p align="center"><a href="https://ironpet.ai">Website</a> · <a href="https://ironpet.ai/docs/">Docs</a> · <a href="https://ironpet.ai/docs/iphone/">iPhone app</a> · <a href="https://ironpet.ai/blog/">Blog</a></p>

A little assistant that lives on your device, with a pet that can run your agents. Ghost, a chibi direwolf in a Night's Watch cloak, floats above your windows, remembers what matters, keeps an inbox, reacts to what Cursor and Claude Code are doing, and opens a chat where you can type, dictate or show him your screen at your desk, or from the iPhone app when you're away from it.

<p align="center"><a href="https://ironpet.ai/videos/intro.mp4"><img src="docs/readme/intro-video.jpg" width="720" alt="Play the ironpet preview video, 24 seconds"></a></p>

<p align="center"><a href="https://ironpet.ai/docs/pets/"><img src="docs/readme/pets-and-dream-pet.png" width="760" alt="The six pets waving: Ghost the direwolf, Mochi the mint wolf, a hamster, a panda, a bunny and a cat, next to a question mark for your dream pet, which your pet can draw for you"></a></p>

## What it does

- **Watches your agents.** Cursor, Claude Code, Codex, Gemini CLI, GitHub Copilot and Pi report to Ghost through hooks. He shows the most urgent state with a count badge, sums up what each agent did, and a click jumps to its terminal tab or editor. [Agents](https://ironpet.ai/docs/agents/)
- **Chat.** <kbd>⌥⌘G</kbd> or a click on Ghost opens a chat with any coding agent that speaks the [Agent Client Protocol](https://agentclientprotocol.com), in your current project. Edits and commands wait for **Allow / Deny**. No coding agent on your Mac? Sign in with your Claude or ChatGPT account, or use the built-in agent with your own model API key. [Chat](https://ironpet.ai/docs/chat/)
- **Writes for you.** Press <kbd>⌃⌥R</kbd> in any message field and Ghost writes the reply there, in the tone of the app, or rewrites what you selected. It learns your writing rules per app or website from what you send and how you edit its drafts. [Fill this field](https://ironpet.ai/docs/using-ironpet/#fill-this-field)
- **Voice.** Dictate into the chat or any app, hear replies read aloud, or press <kbd>⌃⇧V</kbd> or say "Hey Ghost" and talk to the chat, all on models that run on your Mac or on a speech server you choose. [Voice](https://ironpet.ai/docs/voice/)
- **Screen help.** Ask about the front window or a region you drag, and, if you turn it on, let agents search what was on your screen or operate other apps. [Screen help](https://ironpet.ai/docs/screen/), [Desktop control](https://ironpet.ai/docs/desktop/)
- **Journal and weekly review.** Ghost writes a short entry about what you did each day and shows the days as a timeline you can ask about. Once a week it tells you where your time went and offers to automate the routines that cost the most. [Journal](https://ironpet.ai/docs/journal/), [Weekly review](https://ironpet.ai/docs/weekly-review/)
- **Remembers.** Ghost learns about you, your projects and the people you work with, as pages you can read and edit, and every new chat starts with them. [Memory](https://ironpet.ai/docs/memory/)
- **Automations.** Break reminders, scheduled jobs, PR, CI and Sentry alerts, watchers and background jobs, which your agent can create for you. [Automations](https://ironpet.ai/docs/automations/), [Alerts](https://ironpet.ai/docs/alerts/)
- **Inbox and dashboards.** Action items from meetings and what watchers find wait in the Inbox; ask Ghost for a small dashboard and it appears in the sidebar. [Inbox](https://ironpet.ai/docs/inbox/), [Dashboards](https://ironpet.ai/docs/dashboards/)
- **Meetings.** Record calls, or a meeting in the room on your Mac or iPhone, and get a transcript and summary with speakers recognised on your Mac. [Meetings](https://ironpet.ai/docs/meetings/)
- **Connections.** Sign in to Composio once and every agent can use Gmail, Calendar, Slack and your other apps. [Connections](https://ironpet.ai/docs/connections/)
- **Several pets, iPhone, Apple Watch, desktop and Telegram.** Add pets that each run a chat of their own, and reach your pet from the [iPhone](https://apps.apple.com/us/app/ironpet/id6837698861) and Apple Watch app, the [Windows](https://ironpet.ai/docs/windows/) and [Linux](https://ironpet.ai/docs/linux/) desktop apps, or a Telegram bot. [Pets](https://ironpet.ai/docs/pets/), [iPhone](https://ironpet.ai/docs/iphone/), [Telegram](https://ironpet.ai/docs/telegram/)

Voice, screen capture, desktop control, meetings, connections, the iPhone API and Telegram stay off until you turn them on. See [Privacy](https://ironpet.ai/docs/privacy/) and [SECURITY.md](SECURITY.md).

| | |
| --- | --- |
| <img src="docs/readme/shots/agents.jpg" alt="The ironpet Agents window listing sessions that need you, are working and are finished"> | <img src="docs/readme/shots/chat.jpg" alt="Ghost's chat window diagnosing and fixing a flaky login test with tool steps"> |
| **Agents:** every agent session, most urgent first | **Chat:** ask Ghost in your project with tool steps |
| <img src="docs/readme/shots/alerts.jpg" alt="The Alerts section with a failed CI run, review requests and an approved pull request"> | <img src="docs/readme/shots/breaks.jpg" alt="Ghost drinking water next to a break reminder bubble"> |
| **Alerts:** CI, reviews and Sentry, with Ask Ghost | **Breaks:** Ghost drinks along with you |
| <img src="docs/readme/shots/inbox.jpg" alt="The Inbox with items from watchers, chats, screen capture and meetings"> | <img src="docs/readme/shots/dashboards.jpg" alt="A Work dashboard in the sidebar with counts, agents that need you and a weekly chart"> |
| **Inbox:** what watchers, chats and meetings leave for you | **Dashboards:** small apps Ghost builds for you |
| <img src="docs/readme/shots/memory.jpg" alt="Ghost's memory page about Maya Chen, with sourced facts and a link to her project"> | <img src="docs/readme/shots/welcome.jpg" alt="Ghost waving with a welcome back bubble listing what happened while you were away"> |
| **Memory:** facts about you, your projects and people | **Welcome back:** what happened while you were away |
| <img src="docs/readme/shots/journal.jpg" alt="The Timeline with a journal entry for each day: what you shipped, reviewed and decided"> | <img src="docs/readme/shots/weekly.jpg" alt="Where your active time went today and this week, per app"> |
| **Journal:** a timeline of what you did each day | **Weekly review:** where your time went |
| <img src="docs/readme/shots/today.jpg" alt="The Today morning brief grouping alerts, meeting follow-ups and waiting agents"> | <img src="docs/readme/shots/pets.jpg" alt="Ghost and Bunny side by side, showing a finished agent update and an Allow or Deny approval bubble"> |
| **Today:** your morning brief from alerts, meetings and agents | **Several pets & approvals:** each pet runs its own chat and asks first |

## Install

Download the latest release from [ironpet.ai/download](https://ironpet.ai/download/), or on an Apple Silicon Mac:

```bash
brew install --cask irtazahashmi/ironpet/ironpet
```

To build from source (also the way to install on an Intel Mac):

```bash
git clone https://github.com/irtazahashmi/ironpet.git
cd ironpet
./scripts/install.sh
```

ironpet needs macOS 14 or later, and an agent: one you already have signed in, such as Claude Code, Cursor, Codex or Gemini CLI, a Claude or ChatGPT account you sign in to in-app, or the built-in agent with an Anthropic, OpenAI or OpenRouter API key. Building also needs the Xcode command line tools, Bun and npm. [Getting started](https://ironpet.ai/docs/getting-started/) has the full requirements, the permissions macOS asks for, and what the onboarding window sets up. [Uninstall](https://ironpet.ai/docs/uninstall/) explains how to remove it. On Windows, grab the unsigned zip from [GitHub Releases](https://github.com/irtazahashmi/ironpet/releases) ([Windows](https://ironpet.ai/docs/windows/), [Linux](https://ironpet.ai/docs/linux/)).

### On your iPhone and Apple Watch

<a href="https://apps.apple.com/us/app/ironpet/id6837698861"><img src="web/public/app-store-badge.svg" height="40" alt="Download ironpet on the App Store"></a>

Approve agent commands, chat with your pet, use voice mode, record meetings and clear your Inbox away from your desk. The app pairs with one or more Macs in Settings → Devices over your Wi-Fi or Tailscale to sync chats, Inbox, Memory, meetings and dashboards, or runs on its own with the built-in phone agent and your own API key, with no ironpet cloud or account. It also includes an Apple Watch companion for voice chat, tool approvals and a complication. It needs iOS 17 or later; **Try the demo** shows every tab with sample data before you pair. [iPhone](https://ironpet.ai/docs/iphone/)

## How it works

```mermaid
flowchart LR
    Cursor[Cursor IDE / CLI] -- hooks --> Hook[~/.ironpet/bin/ironpet-hook]
    Claude[Claude Code] -- hooks --> Hook
    Hook -- "HTTP 127.0.0.1 + token" --> App[ironpet]
    App -- "ACP over stdio" --> Agent[cursor-agent acp / gemini --acp / adapter + your claude]
    Agent -- "session/request_permission" --> App
```

- Hooks only report status for agents you started yourself. They never block an agent: one-second timeout, always succeed. A chat that ironpet runs over ACP sets `IRONPET_ACP_RUN=1`, and the hook script skips it, so the run is not listed twice.
- Chat approvals are ACP `session/request_permission` requests that ironpet answers. An agent that never sends one runs its tools without asking, and ironpet cannot change that; see [SECURITY.md](SECURITY.md).
- The agent process stays alive between messages. Stop sends `session/cancel`. Reopening a thread from history uses `session/load`.
- `sidecar/` holds the Claude Code, Codex and Pi adapters. `scripts/bundle.sh` bundles each into one `.mjs` file (Bun is needed to build, not to run) and copies them to `IronPet.app/Contents/Resources/acp/`.
- Everything is local. Chat goes through your existing agent logins; ironpet has no API keys of its own.

[SPEC.md](SPEC.md) has the full design and the decisions behind it, and [SECURITY.md](SECURITY.md) everything ironpet reads and writes.

## Contributing

```bash
swift build      # debug build
swift test       # unit tests
```

[CONTRIBUTING.md](CONTRIBUTING.md) covers the dev setup, end-to-end tests, the website in `web/`, the iOS app and releases.

## License

[MIT](LICENSE)

## Third-party software

- [FluidAudio](https://github.com/FluidInference/FluidAudio), Apache-2.0. Runs speaker diarization on this Mac.
- The diarization models FluidAudio downloads on first use: the pyannote speaker-diarization community-1 pipeline and WeSpeaker embeddings, converted to Core ML by FluidInference ([speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml)), CC-BY-4.0.

---

[![As seen on Open Source Alternatives](https://www.opensourcealternatives.to/badge-osa.svg)](https://www.opensourcealternatives.to)
