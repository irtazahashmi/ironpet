---
title: Journal
description: A written timeline of what you did each day, kept on your Mac from what ironpet already records.
section: Features
order: 9.5
---

Each day ironpet writes a short journal entry about what you did, so you can scroll back through your days, open one, and ask about it. You write nothing. The entry is built from data ironpet already keeps on this Mac: screen captures (when screen capture is on), meetings and their summaries, Inbox items you added or finished, agent turns that ended, automations that ran and what you said to your pet.

**Systems.** The server writes the journal on macOS, Linux and Windows. On macOS an entry also uses the screen text and the time per project from screen capture. A Linux or Windows server does not read its own screen. It uses the screen text and the active time that a [desktop app](/docs/screen/) on another computer, or on the same one, sends it when you turn on Screen capture in the server's Settings. Without that, an entry there comes from chats, meetings, agents and the Inbox, and says that it has no screen text.

A window that was open on another computer is marked with that computer's name, for example "Notes on Work laptop", so the entry can say where you worked. The time per project adds up the time of every computer.

An entry has a few sections, one per project or area, with a handful of bullets each. The bullets say what you did ("Reviewed PR #217 for the Node types update"), not what was on the screen. PRs, issues and documents are links that open in your browser.

## The Timeline

The **Timeline** row in the sidebar lists your days, newest first. Each card shows the weekday and date, the first three bullets with their formatting, and the icons of the apps you used most that day.

- **Open a day.** Click a card to read the whole entry. While screen capture is on, the time per project from the active-time ledger is shown under the entry, with the project rules from the weekly review settings.
- **Jump to a day.** Pick a date in "Jump to a day". If that day has no entry, the page says so.
- **Summarise.** The Summarise menu sends the entries of a day, this week, last week, this month or last month to your active agent's chat, with a request for a short summary.
- **Write again.** On an open day, the regenerate button writes that day's entry again, also when the day is finished.

## When entries are written

- Today's entry is written when the first activity arrives and rewritten once an hour, only when something new happened. The hourly update runs on your active agent's cheap model when it has one (Claude Code uses `haiku`).
- The entry for a day is finished on the agent's normal model after the day ends, or after 3 hours with no activity. New activity on the same day makes the entry live again.
- If ironpet was not running, the first activity of a new day writes the entries of up to 3 earlier days that have none.
- A finished entry for an earlier day is never changed by new captures. Only the regenerate button rewrites it.
- A day with nothing in it gets no entry.

With several Macs paired, only the [job host](/docs/iphone/#job-host) writes entries.

## Privacy

Everything stays on this Mac. Screen text comes from stored captures, and the journal screens them again with the capture rules: apps on the never-capture list or the built-in password manager list, private browser windows, denied hosts and unsafe addresses are left out, including captures taken before you added an app to the list. Secrets are redacted before text goes to the agent.

Screen text and your chat messages go only to your own active agent, in a run that cannot use tools or change files. With screen capture off, the entry is built from meetings, tasks, chat and agents only and ends with "Screen activity was not recorded."

## Ask your agent

Agents you run in ironpet can read the journal with the `journal_get` tool. Give `date` for one day, or `since` and `until` for a range of up to 62 days. Dates accept `today`, `yesterday`, `2026-11-18` or an age such as `3d`. The tool returns the entries oldest first. Questions such as "what did I do last Tuesday?" are answered from the journal first and from screen search second.

## Settings

Settings → Screen has a Journal group with the on switch, how long entries are kept (steps of 30 days) and a button that deletes every entry. The same two keys are in `config.json`, `journal.enabled` (on by default) and `journal.retentionDays` (default 365). See [Configuration](/docs/configuration/#journal).
