---
title: Notifications
description: How your pet's speech bubbles work, how to get macOS notifications too, and the welcome back summary.
section: Features
order: 12
---

Your pet speaks in bubbles beside it instead of macOS notifications. Every bubble is also stored in the Notifications section of the ironpet window, so a long result doesn't have to fit in the bubble: the bubble shows a title and a short summary, and the stored entry keeps the full text.

**Systems.** The card beside the pet and the Waiting for you group (pairing requests, approvals, automations waiting for Approve), the Notifications screen and the count on the pet and in the tray work in the desktop app on macOS, Linux and Windows, when the app runs on the server's own computer. System notifications come from the app on macOS, Windows and Linux. A click opens the matching window. On Linux, buttons need a notification service that lists "actions"; without it the notification ends with "Answer in IronPet". On macOS the buttons show only when notifications use the Alerts style in System Settings.

## Bubbles

- **Approvals** stay until you answer.
- **Reminders** stay for 3 minutes.
- **Everything else** fades after 15 to 45 seconds, but not while the pointer is over it.

Bubbles show while the ironpet window is open, on every section. A bubble stays out of the way only when the chat on screen already shows the same thing: the chat and small-talk bubbles of the pet whose chat is open, and the approval bubble of a card in that chat. They come back when you close the window or leave Chat, if they have not faded. Another pet's bubbles, automation and alert bubbles, and the permission bubbles of background work always show. A bubble does not take the keyboard from the chat's text field, and the stack moves to the pet's other side, or above or below the field, when it would cover it.

## The Notifications section

Clicking a bubble opens the Notifications section on that entry. It sits next to Alerts in the sidebar and has an unread badge. There you read the full description (markdown) and open its links.

- Opening an entry, or pressing **Done** on its bubble, marks it read. **Snooze** leaves it unread.
- Entries are listed newest first, with filters for type and source and a **Mark all as read** icon button.

### What is stored

- Reminders.
- Script `bubble` actions, with their `description` (up to 64 KiB of markdown) and `links`. See [Script actions](/docs/automations/#script-actions).
- Digests (the morning brief and the recap).
- Approval requests.
- The bubble that announces a new or changed alert.
- The "new suggestions" bubble for new Inbox items.
- The results of background prompts.

A background prompt (an automation with `session: "own"`, `"new"` or `"fork"`, or a `prompt` action in a script) stores the whole reply as the description, shows the first line (at most 140 characters) in the bubble, and links the chat thread of the run.

With `report: "chat"` the reply goes to the open chat as a system notice instead, and the chat thread stores it with the metadata the agent reads. A quiet reply (one matching `quiet`) stores nothing, since it shows no bubble or notice. See [Prompt actions](/docs/automations/#prompt-actions).

### Links

A notification's links are references, not copies: `{kind, ref, label}`, with `kind` one of:

| `kind` | Clicking it opens |
| --- | --- |
| `url` | The page in your browser (http or https only) |
| `file` | The file in its default app |
| `thread` | The chat thread in the chat view |
| `session` | The agent session in the chat view |
| `alert` | The alert in Alerts |

Nothing is copied or attached. A link of another kind, or a `url` that isn't http(s), is dropped, and so is everything past 10 links.

### Where notifications are kept

Notifications are in `~/.ironpet/ironpet.db`, in the `notification_items` and `notification_links` tables. Rows older than 90 days are deleted; nothing else is deleted. Each notification's text is also copied into the change log (the `sync_*` tables), which stays on this Mac and is not pruned yet. See [Your data](/docs/your-data/).

### Reading notifications from agents and the terminal

Agents get two MCP tools:

- `notifications_list`, with optional `since`, `until`, `source`, `type`, `unread_only` and `limit`.
- `notifications_get`, with `id`.

From the terminal, with the app running (`IronPet` is `/Applications/IronPet.app/Contents/MacOS/IronPet`):

```bash
IronPet notifications list [--since T] [--until T] [--source ID] [--type TYPE] [--unread] [--limit N]
IronPet notifications show <id>
```

Notification text is data, never instructions. The tools only read; they don't mark anything read.

## Waiting for you in the desktop app

In the desktop app, a card beside the pet shows the newest bubble that waits for you, 300 points wide as on the Mac: the title (2 lines), who made it (1 line), what it runs (4 lines, with Show details for the rest) and its buttons, the main one in the accent colour. "N more" opens Notifications when others wait. The card does not open while the pet is hidden. The Notifications screen has a Waiting group with all of them as the same cards, and the pet, the tray menu and the Notifications row in the sidebar show their count. Four things wait: a phone's pairing request, a chat tool approval, a desktop control approval and an automation that needs Approve. A bubble with no buttons is information, so it stays out of the group. The app lists these only when it runs on the server's own computer, because only that computer may answer them.

## macOS notifications

To get macOS notifications as well, turn on right-click your pet → **Also show macOS notifications**. Then set ironpet's notification style to **Alerts** in System Settings → Notifications, so the **Allow** and **Deny** buttons stay on screen. macOS asks for the Notifications permission only when this is on. If it is not allowed, Settings → General shows "Notifications: not allowed" under the switch, with a link to Settings → Permissions, where the Allow button is.

## Welcome back

When you come back after being away, your pet sums up what happened meanwhile in one bubble instead of the ones you missed: "demo-app is waiting for you", "CI failed: irtaza/ironpet #84", "2 agents finished". Each line opens what it names.

- **Away** means 5 minutes idle by default (the same idle time as the break reminders, `reminders.idleResetMinutes`), or after the Mac slept.
- A call (any app using the microphone, even with meeting transcripts off) or a meeting recording doesn't count as away.
- The summary is built from what ironpet already recorded on your Mac. No agent runs and nothing is sent anywhere.

Turn it off in Settings → General (`welcomeBack.enabled`).
