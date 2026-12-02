---
title: Using ironpet
description: Everyday shortcuts, moving your pet, finding your way around the window, and quick tips.
section: Basics
order: 2
---

Almost everything in ironpet is one click or one shortcut away. Click your pet (or press <kbd>⌥⌘G</kbd>) to open the ironpet window, right-click your pet for quick actions, and press <kbd>⌘,</kbd> for Settings.

## Everyday shortcuts & actions

| What you want to do | How |
| --- | --- |
| Chat with your pet | Click your pet or press <kbd>⌥⌘G</kbd>. (If Accessibility is already allowed, any text you highlighted in another app attaches automatically.) |
| Ask about your front window or a region | <kbd>⇧⌥⌘G</kbd> (front window) or <kbd>⌃⌥⌘G</kbd> (drag a box around anything on screen) |
| Check your Inbox, alerts or active agents | Click your pet when it taps you, or open the ironpet window |
| Approve an action | Click **Allow** or press <kbd>⌘↩</kbd> on the bubble card |
| Move your pet | Drag it anywhere on your screen — it stays right where you leave it |
| Open Settings | <kbd>⌘,</kbd>, the Settings row in the sidebar, right-click your pet → **Settings…**, or the Dock icon |
| Change text size | **View** menu (<kbd>⌘+</kbd>, <kbd>⌘-</kbd>, <kbd>⌘0</kbd>; <kbd>⌘=</kbd> in the ironpet window) or **Settings → General → App → Text size** |
| Get a morning brief or evening recap | Open **Automations** (or ask your pet in chat) to schedule a `brief` or `recap` — built from data already on your Mac |
| Pair an iPhone | **Settings → Devices**: turn on the remote API and scan the QR code in the iPhone app. See [iPhone](/docs/iphone/) |
| Make your pet do tricks | Right-click your pet → **Actions** (wave, dance, zoomies, nap…) |

When you open chat from an everyday app (like Mail, Slack or a browser), you can pick a specific project or choose **No project** for a general question.

## Inside the ironpet window

The sidebar keeps everything tidy in one place:

- **Chat** — talk to your assistant (type, dictate, or attach your screen). See [Chat](/docs/chat/).
- **Inbox** — action items from meetings and messages flagged by watchers, waiting until you mark them done. See [Inbox](/docs/inbox/).
- **Transcripts** — past meetings with summaries, transcripts, and **Ask** (with your pet's name). See [Meetings](/docs/meetings/).
- **Memory** (brain icon) — editable pages about you, your projects and the people you work with. See [Memory](/docs/memory/).
- **Automations & Actions** — break reminders, recurring checks, morning briefs and background watchers. See [Automations](/docs/automations/).
- **Today** — appears when your morning brief or evening recap is on.
- **Custom dashboards** — any mini app you asked your pet to build appears as its own row in the sidebar. See [Dashboards](/docs/dashboards/).
- **Agents & Alerts** — watched coding-agent sessions plus GitHub/Sentry alerts (hide these anytime if you don't use coding agents). See [Agents](/docs/agents/) and [Alerts](/docs/alerts/).
- **Notifications & Screen** — recent pet bubbles and opt-in screen captures.

The window stays open when you switch apps so you can glance at it alongside your work.

### Customising the sidebar

- **Jump with keys:** Press <kbd>⌘1</kbd> through <kbd>⌘9</kbd> to switch visible sidebar sections even while typing in chat.
- **Reorder or hide sections:** Drag icons to reorder, or right-click the sidebar to hide sections you don't need (for example, hiding **Agents** and **Alerts** for a pure personal-assistant workspace). Chat stays visible.
- **Collapse to an icon rail:** Press <kbd>⌃⌘S</kbd> (or drag the sidebar edge narrower) to shrink the sidebar to a compact icon rail with count badges.

## Opening and referencing records

Every meeting, automation, capture, notification and memory page has a short ID under its date (such as `meeting_9f3c1e`). Click the copy button beside an ID to paste it into chat, or click any ID mentioned in a reply to jump straight to that record on your Mac or iPhone.

## Welcome back

Step away for 5 minutes (or wake your Mac from sleep), and instead of flooding you with missed bubbles, your pet greets you with one calm summary of what arrived while you were away. Click any line to jump straight to it. It's built entirely from what ironpet already recorded locally — no AI call, nothing sent anywhere. (Active calls don't count as away. Turn it off anytime in **Settings → General**.)

## Dashboards

Ask your pet for a small personal app in plain English — *"build a board of what needs me today"* — and it appears right in your sidebar with its own saved data and buttons that act only on what you approve. See [Dashboards](/docs/dashboards/).

## Settings

Press <kbd>⌘,</kbd> to open Settings in its own window: General, Memory, Inbox, Prompts, Automations, Integrations, Voice, Meetings, Usage, Screen and Devices. Everything is stored locally in `~/.ironpet/config.json`; see [Configuration](/docs/configuration/).
