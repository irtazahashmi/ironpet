---
title: Introducing ironpet
description: ironpet is a personal assistant that lives on your device — a pet beside you that remembers, keeps an inbox, and can watch and chat with your coding agents.
date: 2026-11-27
author: Irtaza Hashmi
---

ironpet is a personal assistant that lives on your device. A pet beside you that remembers, keeps one inbox, takes meeting notes and runs reminders — and when the work needs a coding agent, it can orchestrate those too. The agent story is how it started.

Most of my coding now happens through agents. I start a task in Cursor, another in Claude Code in an iTerm tab, and then I go and do something else while they work. That part is great. The part that isn't great is coming back twenty minutes later to find that one of them finished in the first two minutes, and another has been sitting there the whole time waiting for me to approve a command.

Agents run in the background, and the background is exactly where you stop paying attention. I wanted something that sat on my screen, stayed out of the way, and told me when an agent needed me. So I built ironpet.

## Meet your assistant

ironpet puts a pet beside you. The default is Ghost, a chibi white direwolf in a Night's Watch cloak who floats above your windows. Here's what it does today.

**It remembers.** Chats are saved and can be reopened. When a chat goes quiet, your pet saves the lasting facts about you, your projects and the people you work with, and every new chat starts with them. You can see and edit every page it keeps in the Memory section.

**It keeps an Inbox.** Action items from your meetings, and things your watchers or agents find, wait in the Inbox until you mark them done or remove them.

**It reminds you.** Drink water, stretch, rest your eyes, counted only while you're at the keyboard, and nudged a little early while an agent is working so you take the break while you'd be waiting anyway. Your pet drinks or stretches along with you. These are ordinary automations, so you can ask your agent to add scheduled jobs and watchers too, like PR and CI alerts.

**It can hand hard work to agents.** Cursor (IDE and CLI), Claude Code, Codex, Gemini CLI, GitHub Copilot and Pi report through hooks. Your pet shows the most urgent state across your sessions, and a click jumps to the terminal tab or editor. Press <kbd>⌥⌘G</kbd> to chat with any agent that speaks the Agent Client Protocol; when it asks before editing a file or running a command, you get Allow or Deny. The [For developers](/developers/) page goes deeper.

**It's on your iPhone.** Pair a phone in Settings and you can see your pet, chat, answer approvals and check your Inbox away from your desk. The phone talks only to your device, over your Wi-Fi or Tailscale.

There's more, including voice, screen help and meeting transcripts, and most of it is off until you turn it on.

## Local and open source

ironpet runs on your device and keeps its data in `~/.ironpet`. It has no API keys of its own: chat goes through the sign-in your agents already have, so there's nothing extra to pay for. Every feature that would send something off your device, such as voice, alerts, Telegram or the iPhone connection, is off by default, and SECURITY.md lists everything ironpet reads and writes.

It's open source under the MIT license.

## Getting it

ironpet needs macOS 14 or later and at least one signed-in coding agent. On an Apple Silicon Mac, download the DMG from the GitHub Releases page, or install it with Homebrew:

```bash
brew install --cask irtazahashmi/ironpet/ironpet
```

On an Intel Mac, clone the repository and run `./scripts/install.sh` to build it from source.

On first launch, a welcome window asks what your pet may do, and nothing outside `~/.ironpet` changes until you press Start.

## What's next

This website is the first step. The homepage frames ironpet as a personal assistant; the [For developers](/developers/) page keeps the deep agent-watching pitch. The docs cover installing, every feature and the full configuration, in smaller pieces than the README. If something is unclear or missing, open an issue on GitHub.
