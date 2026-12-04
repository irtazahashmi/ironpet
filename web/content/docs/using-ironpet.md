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
| Draft a reply to the conversation on screen | <kbd>⌃⌥R</kbd>. See [Draft a reply](#draft-a-reply) |
| Check your Inbox, alerts or active agents | Click your pet when it taps you, or open the ironpet window |
| Approve an action | Click **Allow** or press <kbd>⌘↩</kbd> on the bubble card |
| Move your pet | Drag it anywhere on your screen — it stays right where you leave it |
| Open Settings | <kbd>⌘,</kbd>, the Settings row in the sidebar, right-click your pet → **Settings…**, or the Dock icon |
| Change text size | **View** menu (<kbd>⌘+</kbd>, <kbd>⌘-</kbd>, <kbd>⌘0</kbd>; <kbd>⌘=</kbd> in the ironpet window) or **Settings → General → App → Text size** |
| Get a morning brief or evening recap | Open **Automations** (or ask your pet in chat) to schedule a `brief` or `recap` — built from data already on your Mac |
| Pair an iPhone | **Settings → Devices**: turn on the remote API and scan the QR code in the iPhone app. See [iPhone](/docs/iphone/) |
| Make your pet do tricks | Right-click your pet → **Actions** (wave, dance, zoomies, nap…) |

When you open chat from an everyday app (like Mail, Slack or a browser), you can pick a specific project or choose **No project** for a general question.

## Draft a reply

Press <kbd>⌃⌥R</kbd> in any app that shows a conversation: Slack, Mail, Messages, a browser. ironpet reads the text of the front window through Accessibility, asks your active agent for a reply, and shows it in a small panel next to the message field. The agent writes in the language of the conversation and in your voice, using what memory, your tasks and recent screen text say about you and the people involved.

- **Tone** at the top of the panel is a dropdown with **Default**, **Slack** and **Email**, which picks how the reply is written. Each press starts at Default. Choosing another tone writes the draft again from the same conversation, without reading the window again. The pencil next to it opens that tone's text in its own window. The tones are the same prompts as in **Settings → Prompts** (Reply drafts: default tone, Slack tone, email tone), so you can also reset them there.
- **Insert** puts the draft in the message field and sends nothing. When no field has focus, ironpet pastes it the way dictation does and puts your clipboard back.
- **Edit** opens the active agent's chat with the draft and the conversation attached. Type what to change, such as "make it shorter".
- **Discard** closes the panel and leaves the field as it was.

The read happens only when you press the shortcut and is not saved to screen memory. It works with screen capture off. Password fields are never read, and neither are windows of the apps on the never-capture list or password managers. A private browser window is skipped, and so is everything while capture is paused. The panel says why when it reads nothing.

**Your own voice.** With screen capture on, the draft also sees the last messages you sent in the same app (up to 10, from the same window or person first, then the newest), as examples of how you write. Once a week ironpet also asks your active agent to describe your style (greeting, length, emoji, punctuation, sign-off, common phrases) for each language and kind of conversation once it has seen 5 or more messages. Find the profiles in **Settings → Screen → Writing style**. Edit one and the next draft uses your text, and the weekly job leaves it alone. Clear it to let ironpet write a new one. Nothing from a password manager, a never-capture app, a private window or a denied address is used. With screen capture off, drafts use the conversation only.

Change or clear the shortcut in **Settings → General → Shortcuts → Draft a reply**. It needs Accessibility access.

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
