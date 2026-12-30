---
title: Weekly review
description: Once a week your pet tells you where your active time went and which routines cost the most, with a way to make each one faster.
section: Features
order: 8.7
---

Once a week, by default on Friday at 16:00, your pet reads where your active working time went and posts one report to the chat. It names the routines that cost the most, shows what it saw with dates, and proposes one concrete change for each: an automation, a skill, a dashboard or a change in habit. Each suggestion also lands in the [Inbox](/docs/inbox/) with an **Automate this** button.

**Systems.** macOS, Linux and Windows. The review reads the time ledger that screen capture keeps. A Mac server fills it from its own screen and from desktop apps on other computers. A Linux or Windows server does not read its own screen, so its ledger holds only the active time that desktop apps send it, and the review does not run there until Screen capture is on in the server's Settings and an app has sent time.

The review needs [screen capture](/docs/screen/#screen-capture). Without it there is no record of your time, so the review does not run and Settings says so.

## What counts as active time

ironpet counts time per app, window and page address while you work, using the signals screen capture already uses. Counting stops after 5 minutes without keyboard or mouse input, while the screen is locked and while capture is paused. A call, a recording or a playing video that keeps the display awake keeps counting. Apps on your never-capture list, password managers and private browser windows are never counted. Page addresses are stored without secrets, as screen capture stores them.

Time that a desktop app on another computer measures counts too. The server stores it with that computer's name, and the report adds it to the time it reads. The ledger stays on the server's computer, in `ironpet.db` in its data folder (`~/.ironpet` on a Mac), for as long as screen captures are kept (30 days by default). Delete all captures in Settings → Screen deletes it too.

## The report

The report has the week's active hours compared with the week before, split by area, then the top three to five routines. For each one it gives:

- what it saw, with dates and the issue, PR or page names
- the measured time
- why it is slow
- a concrete improvement, with any saving marked as an estimate

It leaves out anything it cannot back with what it saw. The report is posted to the chat as one message and kept in the Reviews list in the main window, one per week.

The review agent only reads. It has `time_report`, `screen_window`, `screen_search`, memory search, the Inbox, automation history and agent status, and nothing that changes a file, an automation or the Inbox. A request for anything else is refused. The report is sent nowhere else.

## Automate this

Press **Automate this** on a suggestion in the Inbox and a chat opens with the active agent, with the suggestion and its evidence. The agent looks at what you already have, proposes an automation, a skill or an issue, and asks before it creates anything.

If you dismiss a suggestion, it does not come back for the same routine unless the time you spend on it grows.

## Time view and project rules

The Time view in the main window shows today and this week by app. Agents can read the same numbers with the `time_report` tool, grouped by app, window or project.

Project rules file time under a name, for example every page under `github.com/acme/*` as "Acme". Edit them in Settings → Screen. A rule can also be an app name. The first matching rule wins.

## Settings

Settings → Screen sets the day and time, and turns the review off. The default is Friday at 16:00. Turning the review off keeps the ledger and the Time view running. The keys are in [Configuration](/docs/configuration/) under `review`. The review's prompt is in Settings → Prompts.
