<p align="center"><img src="Resources/icon-1024.png" width="128" alt="Ghost, the ironpet app icon"></p>

<h1 align="center">ironpet</h1>

<p align="center"><strong>Run your coding agents from Mac, iPhone, and Watch.</strong></p>

<p align="center">
  <a href="https://ironpet.ai/download/"><img src="docs/readme/download-for-mac.png" height="40" alt="Download ironpet for macOS"></a>
  &nbsp;
  <a href="https://apps.apple.com/us/app/ironpet/id6837698861"><img src="web/public/app-store-badge.svg" height="40" alt="Download ironpet for iPhone on the App Store"></a>
</p>

<p align="center"><a href="https://ironpet.ai">Website</a> · <a href="https://ironpet.ai/docs/">Docs</a> · <a href="https://ironpet.ai/docs/iphone/">iPhone app</a> · <a href="https://ironpet.ai/blog/">Blog</a></p>

<p align="center">
  <a href="https://www.opensourcealternatives.to"><img src="https://www.opensourcealternatives.to/badge-osa.svg" height="32" alt="As seen on Open Source Alternatives"></a>
  &nbsp;
  <a href="https://worthatap.com/apps/ironpet"><img src="https://worthatap.com/assets/badges/listed-worthatap.svg" height="32" alt="Listed on Worth a Tap"></a>
</p>

Free, open-source companion for Claude Code, Cursor, Codex, and Gemini CLI. Ghost, a chibi direwolf floating beside your windows, watches every agent session, puts Allow / Deny approvals on your Mac, iPhone, and Apple Watch, and keeps local memory, voice, screen help, and meeting notes on your device.

https://github.com/user-attachments/assets/121f912e-99e9-4ba7-a3e0-873916015bea

<p align="center"><a href="https://ironpet.ai/docs/pets/"><img src="docs/readme/pets-and-dream-pet.png" width="760" alt="The six pets waving: Ghost the direwolf, Mochi the mint wolf, a hamster, a panda, a bunny and a cat, next to a question mark for your dream pet, which your pet can draw for you"></a></p>

## What it does

- **Watch and approve coding agents.** Claude Code, Cursor, Codex, Gemini CLI, GitHub Copilot, and Pi report live status through hooks. Press <kbd>⌥⌘G</kbd> or click Ghost to chat over the [Agent Client Protocol](https://agentclientprotocol.com) with **Allow / Deny** approvals, or sign in with Claude, ChatGPT, or your own API key. [Agents](https://ironpet.ai/docs/agents/), [Chat](https://ironpet.ai/docs/chat/)
- **Mac, iPhone, and Apple Watch.** Pair the [iPhone and Apple Watch app](https://apps.apple.com/us/app/ironpet/id6837698861) over Wi-Fi or Tailscale to approve commands, talk in voice mode, and clear your Inbox away from your desk. Also available on [Windows](https://ironpet.ai/docs/windows/), [Linux](https://ironpet.ai/docs/linux/), and [Telegram](https://ironpet.ai/docs/telegram/).
- **Voice, screen help, and writing.** Talk with <kbd>⌃⇧V</kbd> or "Hey Ghost" using local speech models, ask about any window or screen region, or press <kbd>⌃⌥R</kbd> in any app to draft replies in your own style. [Voice](https://ironpet.ai/docs/voice/), [Screen help](https://ironpet.ai/docs/screen/), [Fill this field](https://ironpet.ai/docs/using-ironpet/#fill-this-field)
- **Local meetings, memory, and daily review.** Record calls or in-room meetings with on-device speaker diarization, keep editable Memory pages about your projects and people, and review a daily journal and weekly time breakdown. [Meetings](https://ironpet.ai/docs/meetings/), [Memory](https://ironpet.ai/docs/memory/), [Journal](https://ironpet.ai/docs/journal/)
- **Automations, inbox, and custom pets.** Get PR, CI, and Sentry alerts, run scheduled watchers, build mini dashboards, connect apps with your own account, directly or through Composio, and pick from six bundled pets, import Codex pets, or draw your own. [Automations](https://ironpet.ai/docs/automations/), [Dashboards](https://ironpet.ai/docs/dashboards/), [Pets](https://ironpet.ai/docs/pets/), [Full docs](https://ironpet.ai/docs/)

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
| <img src="docs/readme/shots/pets.jpg" alt="Ghost and Bunny side by side, showing a finished agent update and an Allow or Deny approval bubble"> | |
| **Several pets & approvals:** each pet runs its own chat and asks first | |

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

Approve agent commands, chat with your pet, use voice mode, record meetings and clear your Inbox away from your desk. The app pairs with one server (your Mac) in Settings → Devices over your Wi-Fi or Tailscale and keeps a copy of its chats, Inbox, Memory, meetings and dashboards, so it reads them offline and queues your edits until the server is back. It has no ironpet cloud or account. It also includes an Apple Watch companion for voice chat, tool approvals and a complication. It needs iOS 17 or later; **Try the demo** shows every tab with sample data before you pair. [iPhone](https://ironpet.ai/docs/iphone/)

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
- `sidecar/` holds the Claude Code, Codex and Pi adapters. `scripts/bundle.sh` bundles each into one `.mjs` file (Bun is needed to build, not to run) and copies them to `IronPet.app/Contents/Resources/acp/`. The desktop packages carry them too: `IronPet Desktop.app/Contents/Resources/acp/` on macOS, `/usr/lib/ironpet/acp/` in the Linux `.deb` and `acp/` in the Windows zip.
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
