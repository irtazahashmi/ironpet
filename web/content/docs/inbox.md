---
title: Inbox
description: The Inbox collects action items from meetings, watchers, chats and agents until you mark them done or remove them.
section: Features
order: 10
---

The Inbox holds things that need a decision from you: action items from your meetings, and things your watchers or agents found, such as an email that needs a reply or an issue. Click your pet, then **Inbox** in the sidebar. The iPhone's Inbox tab shows the same items as a task list (see [On the iPhone](#on-the-iphone)).

**Systems.** The Inbox and its scan of new chat messages run in the server on macOS, Linux and Windows. The scan also reads screen text on macOS only, because screen capture exists only there.

ironpet has no task list. If you tell your pet in the chat what you did, it can save that as a [memory](/docs/memory/) note instead.

## Items

An item has a title, optional notes (shown as the description), a due date and labels, and links to every source it came from (a meeting, a mail or an issue URL).

## Needs you

On the Mac, a **Needs you** list sits above the items while the Inbox is open. It shows what waits for you right now:

- A Herdr terminal labelled `hr.status=needs-you`. **Focus** brings that terminal to the front.
- A watched coding agent that stopped at a question or a permission prompt. **Focus** jumps to its terminal or editor.
- One of your open pull requests that is green, mergeable, not a draft, not waiting for changes or a review, and has no auto-merge. **Open** shows it on GitHub.
- An open pull request that asks you for a review.

Needs you is never stored and no review run builds it. ironpet reads `hc ls --label hr.status=needs-you --json` every 5 seconds and runs one `gh api graphql` call at most every 60 seconds, only while the Inbox is open. An entry goes away on the next read after its state changes: the label is removed, the agent continues, the pull request merges or you give the review. The list shows 5 entries and a "Show more" button for the rest.

If `hc` or `gh` is not installed, not signed in or fails, ironpet leaves that part out and the rest of the Inbox works as before. The list needs no setting. Pull requests come from the account `gh` is signed in to on its default host.

## Grouping

Pick one of three groupings. The Mac and the iPhone each remember their own choice, and the Inbox opens with it after a restart.

- **By source** is one group for each place an item came from, newest group on top.
- **By date** is the default. It groups by due date, in this order: Overdue, Today, Tomorrow, This week (to the end of the calendar week), Later and No due date. A group with no items is left out, and each shows its count. Inside a group the earliest due date comes first, then the newest added. An item with no due date, or with a due date written as words such as "Friday", is under No due date, split by the day it was added: Today, Yesterday, This week and Older.
- **No grouping** is one list of all open items, newest first, with no headings.

A label filter and a search keep applying when you change the grouping.

## Add and edit a task

On the Mac, the **Add a task** line at the top of the Inbox opens a short form in place: a title, notes, the chips **Today**, **Tomorrow** and **Pick a date** (one of them, and a second click clears it) and **Label**. Nothing is picked when the form opens. The title is required, so **Add task** stays disabled while it is empty and Return adds nothing. Return in the title adds the task, and **Cancel** or Escape closes the form without adding anything. **Pick a date** opens a month calendar under the button. The task lands in its group, for example under Tomorrow. The title and notes can be changed later in the details panel, and the due date and labels in its card.

The iPhone's form has a title, a description, a due date and labels. The title is required, so **Add task** stays disabled while it is empty. The due date is optional and can be set, changed and cleared. A label is free text. Type one and press Return, or click a label that is already on another item. Labels keep the case you typed and are compared without it, so "Car" and "car" are one label. An item has up to 10 labels of up to 40 characters.

An item you add this way is in a group called You. A title that is already in the Inbox is refused, as it is for agents.

## Links to memory pages

A name in an item's title or notes that is the name or an alias of a memory page is a link on the Mac. Project, person, organisation and topic pages are linked, and so is your own page. Click the name on the item's page to open that page in Memory. Only whole words match, ignoring case and accents. A name that fits two pages, such as two people called Anna, stays plain text, and so does a name with no page. The Inbox never creates or edits a memory page, and it does not change the words of an item.

A memory page lists the open items that name it under **Inbox**. An item leaves that list when you mark it done, remove it or it is resolved, or when an edit drops the name. A renamed page keeps its links, a merged page's links go to the page it was merged into, and a deleted page's names become plain text.

On the Mac, a click on a row opens the item's details in a panel beside the list. The list stays visible and usable, and its long texts shorten. The panel shows where the item came from and how long ago, the checkbox and the title, the description, a card with **Due**, **Labels** and **Source**, then the Sources list, **Automate this** for an item the weekly review filed, the history and **Remove from Inbox**. Click the title or the description to change it. Return or leaving the field saves it, and a change that leaves the text as it was writes nothing. **Due** offers Today, Tomorrow, Pick a date and No due date, and the row moves to its new group while the panel stays on the item. **Labels** lists the item's labels (click one to remove it) and **Add a label** opens the used labels. Any open item can be changed, including one a meeting, an automation or an agent added. The item keeps its sources, and its history gets a note by `user` that names the fields you changed, such as "Changed the title and labels." A meeting's due date written as words, such as "Friday", stays until you pick a date or clear it. Items you have marked done or that were resolved can't be edited. An item resolved today opens in the same panel with its reason.

On the iPhone, **Edit** on an item's page opens the form for any open item.

The **Labels** menu in the Mac header shows only the items with one label. It appears once an item has a label.

By default the list is grouped by due date. With **By source** it has one group for each place items came from (Chat, Screen capture, Meeting and so on), with a count, newest first, one line per item. The grouping control in the Inbox header on the Mac, and the button at the top left of the iPhone's Inbox, change that (see [Grouping](#grouping)). An **Open** button shows only for an item with a link.

On the Mac, each open item has a round checkbox. Click it and the item is crossed out where it stands, with a green check. The header's "N open" and its group's count drop by one, and the item is not under Resolved today until you open another section or close the window. Click the check again to reopen it in the same place. Each row shows the source (or, under By source, when the item arrived) and the due date on the right: Yesterday and older dates in red, then Today, Tomorrow, the weekday up to the end of the week, and later a day and month. Pointing at a row, or moving the keyboard focus into it, replaces the due date with a calendar button that changes the due date without opening the details, and a remove button. With VoiceOver a row offers the actions Done (Reopen for a crossed-out row), Change date, Remove and Show details, and its checkbox says "Mark done" or "Reopen" and has the value open or done.

Items resolved today are listed at the end with the reason and the time. Their page says "Resolved by <who> at <time>" and shows the reason as evidence. An item resolved before ironpet stored the resolver shows "unknown".

**Done** and **Remove** both take it off the list, on the Mac and on the iPhone, and neither creates anything else. A **Done** can be undone for as long as the app that marked it keeps running: on the Mac a second click on the checkbox puts the item back with everything it had, under a new id.

## Where items come from

### Meetings

After a meeting summary, the Inbox scan adds the action items marked `owner: Me` to the Inbox, and one bubble without buttons says how many. The scan reads only those items, so the summary text of other people's items goes nowhere. It runs when the summary finishes, and follows **Add from meetings** in Settings → Inbox (`tasks.meetingSuggestions`, on by default). An item already in the Inbox with the same title gets the meeting as another source instead of a second copy. A meeting is read once. A restart, a synced copy or Regenerate sends it to the agent again only when it has a new action item of yours or an item's due date changed. A meeting more than 3 days old adds only items with a due date that is today or later.

- Items owned by someone else stay in the summary.
- Items without an owner, or already in the Inbox, are skipped.
- Turn this off under Settings → Meetings (`tasks.meetingSuggestions`).
- The **Show bubbles** switch under it (`tasks.meetingSuggestionBubbles`) skips only the bubble. The items and the notification are still added.

See [Meetings](/docs/meetings/).

### Chats and the screen

The Inbox scan reads the chat messages that are new and adds what you said you'd do or must act on, for example "remind me to renew the passport". With **Add from the screen** on, it reads the text of new screen captures, so a commitment typed in a chat app gets in. Text you only read, such as a website, an article, docs or someone else's demo, adds nothing. Questions and requests from your pet or from a coding agent, such as "Should I delete the models?" or "Merge PR #12", add nothing either, because only what you said you would do counts. An item an automation or agent adds from an email quotes the sentence that asks for something in its notes, and a deadline in the email, such as "before December 27", is its due date.

With several Macs paired, the scan and the review run on the [job host](/docs/iphone/#job-host) only. It also reads the chats you had on your other devices, from the moment it became the host. Each source has its own switch under Settings → Inbox, and chats and the screen are off by default. The scan can add an item or add information to an open item, such as a link, a due date, a note or a source. It never marks an item done. Text more than 3 days old (a chat or screen text whose newest line is that old, or a meeting from that long ago) adds only items with a due date that is today or later, because older commitments are usually done. The agent reads relative dates such as "Friday" from the date of the text. A chat that appeared after the scan was first turned on is read from its first new message, not from its history. The instructions are the prompt `inbox-scan` in Settings → Prompts, which has a Reset. You set:

| Setting | Key | Default |
| --- | --- | --- |
| Whether it reads chats (Add from chats) | `tasks.inboxScan` | Off |
| Whether it reads meetings (Add from meetings) | `tasks.meetingSuggestions` | On |
| How often it runs | `tasks.inboxScanMinutes` | 30 minutes (5 to 1440) |
| Whether it reads screen text (Add from the screen) | `tasks.inboxScanScreen` | Off. Needs [screen capture](/docs/screen/). |
| Whether its bubble shows | `tasks.inboxScanBubbles` | On. Off skips only the bubble. |

- A run sends only the text since the last run: a chat's text to that chat's own agent, and screen text to the current chat's agent. The agent gets no tools and every permission is refused.
- The scan compares what it finds with the open items by meaning. It adds a new item, adds information to an open item (a link or due date the item lacks, a note, or the place it read as a new source), or leaves the finding out because an open item already covers it. The scan only takes things in. It never marks an item done.
- An item already in the Inbox isn't added again, and one you removed or marked done doesn't come back.
- Apps on the screen capture skip list and secure fields are never read.

### Checking items at their source

The Inbox review looks at what each open item is about and keeps the list true. For each item it finds the subject (the link, then a PR or issue number, a ticket key, a mail thread, a sender, an event name or an ironpet job) and reads that source with the same tools your chat agent has: its MCP servers and command-line tools such as `gh` (github.com and GitHub Enterprise hosts), `acli` for Jira, `gws` for Gmail and Google Calendar, and `hc` for agent terminals, plus ironpet's own jobs and automations. The review runs in the permission mode you picked for that agent in the chat, or the agent's own default mode when you picked none. In that mode it may run only these shell commands without asking: `gh pr view`, `gh pr list`, `gh pr checks` and `gh api` with GET (also with `GH_HOST=host` in front), `acli jira workitem view` and `search`, `gws gmail` and `gws calendar` reads (`list`, `get`), and `hc ls`, `get`, `read` and `file read` (also with `--on machine`). A chained or piped command, a substitution, a redirect and every other command are refused, because nobody is there to answer. It gets a read-only part of ironpet's own tools: `memory_search` and `memory_get` for chats, meetings and notes, `screen_search`, `screen_window` and `journal_get` for the screen and the journal, `inbox_get`, `automations_get`, `automations_history`, `jobs_list`, `jobs_get`, `status_overview` and `status_sessions`. It has no tool that adds, resolves or removes an Inbox item, writes memory, changes an automation or job, or touches dashboards or other apps, and ironpet refuses a call to one even by name. When a later chat message or meeting summary shows you answered or decided an item, or the agent reported it done, the review resolves the item and quotes that message with its time.

- A settled item leaves the list under Resolved, with the evidence as the reason ("PR #418 merged 2026-12-06 14:02") and "Inbox review" as resolver. A merged PR settles review, merge and fix-CI items. A reply from you after the mail settles "reply to" items. A passed event settles "attend" and "prepare for" items, not follow-ups.
- An open item gets a note that starts with `Review <date and time>:` and says the current state in one line. A run that finds the same state adds no second note. The review also fills a missing link or due date.
- Open items about the same subject are merged. The one you edited stays (else the one with a link, else the oldest) and gets a note naming the other, which is resolved as merged.
- A source it can't reach (VPN off, login expired) never settles anything. The chat notice names it once per run. Items older than 14 days with no link are listed as "Still needed?".
- When a run resolved, merged or flagged something, one notice in the main chat lists each item under Resolved, Merged and Still needed? with its link. A run that only added notes posts nothing.

It skips items added in the last hour and items labelled `keep`. It checks an item that was never reviewed or was last reviewed more than 6 hours ago, and GitHub items every run. **Review all now** in Settings → Inbox checks every open item.

It's off by default. Settings: `tasks.inboxReview` (on or off) and `tasks.inboxReviewMinutes` (60 minutes, 15 to 1440). The review's prompt tells it to only read: it never comments, replies, merges, labels, moves a ticket or starts an agent, and never uses Done or Remove. The inbox changes only through the answer that ironpet applies.

### Watchers

A script automation that watches your mail, Slack or GitHub can return `suggest_task` actions (see [Script actions](/docs/automations/#script-actions)). They show up as items marked "From &lt;automation name&gt;", with a link button when the watcher gave a URL, and one bubble per run without buttons. The text comes from outside, so it never reaches an agent.

### Agents

Agents use seven MCP tools:

| Tool | Arguments | What it does |
| --- | --- | --- |
| `inbox_list` | optional `source`, `since`, `include_resolved` | Lists items with their title, notes, due date, labels and sources. |
| `inbox_get` | `id` | Returns the item with its origin and history. |
| `inbox_note` | `id`, `text` | Adds a note to an item. |
| `inbox_add` | `id`, `title`, `notes`, `due`, `url`, optional `same_as`, and an `origin` with `kind`, `ref` and `reason` | Adds or updates an item. |
| `inbox_done` | `id` | Marks an item done. |
| `inbox_resolve` | `id`, `reason`, optional `resolved_by` | Takes an item off the list. The reason is the evidence, such as "PR 398 merged, checked with gh", and must not be empty. |
| `inbox_remove` | `id`, optional `note` | Removes an item. |

- `inbox_add` with an `id` whose item is still in the Inbox updates it, so a follow-up mail that moves a date changes the item.
- `same_as` (or the same `url`) adds a second source to an existing item instead of a second item.
- An `id` whose item you removed or resolved is ignored, and so is a title that's already in the Inbox.
- A note stays with its item and goes when the item is done or removed.
- Agents read labels but can't set them. Labels are the user's.

## From the terminal

With the app running, you can do the same from the terminal. `IronPet` is the app's own executable, `/Applications/IronPet.app/Contents/MacOS/IronPet`, and isn't on your PATH, so call it by that path or add `alias IronPet=/Applications/IronPet.app/Contents/MacOS/IronPet` to your shell profile.

```bash
IronPet inbox list [--source KIND] [--since T] [--json]
IronPet inbox get <id>
IronPet inbox add --title TEXT [--notes TEXT] [--due YYYY-MM-DD] [--url URL]
IronPet inbox note <id> <text>
IronPet inbox done <id>
IronPet inbox remove <id> [--note TEXT]
```

- `list` prints one line per item, or JSON with `--json`. The other commands print JSON.
- `inbox add` takes the same path as `inbox_add`, with the source `cli`, so the same title is one item.
- `T` is an ISO 8601 date, `today`, `yesterday` or an age such as `6h` or `2d`.

For example:

```bash
IronPet inbox add --title "Renew the passport" --due 2026-12-15
```

## Automations on new items

An automation with the trigger `{"type": "inbox"}` runs once for each item that arrives after the automation was created. The item is in `{{item.id}}`, `{{item.title}}`, `{{item.notes}}`, `{{item.due}}`, `{{item.url}}`, `{{item.source}}` and `{{item.created}}`.

- Items already in the Inbox don't run it, and it doesn't run for an item it filed itself.
- A shell or prompt action an agent wrote waits for your approval as for any automation, and an item that arrives before the approval doesn't run it.
- In a shell action each item value is quoted.

See [Automations](/docs/automations/).

## On the iPhone

The iPhone's Inbox tab is a task list. The header says "Inbox" and "N open". The button at the top left changes the grouping, and it opens By date until you pick another one.

- **Checkbox.** Each open item has a round checkbox. Tapping it marks the item done and crosses it out in place, with a check, and "N open" and its group's count drop by one. A second tap reopens it in the same place with its due date, labels, description and sources. The item goes to Resolved today when you switch to another tab, and from then on it can't be reopened on the phone.
- **Rows.** A row shows the title (two lines at most), the due date (red when overdue) and the source, the first label as a capsule, and **Open** for an item with a link. By date leaves out the due date when the heading already says it (Today, Tomorrow). By source shows when the item arrived instead of the source name.
- **Add a task.** The **Add a task** bar above the tab bar opens a short form over the keyboard with a title, notes, **Today**, **Tomorrow**, **Pick a date** and **Label**. Nothing is picked when it opens, and a second tap on a date chip clears it. **Add task** stays disabled while the title is empty, and **Cancel** adds nothing.
- **Details.** A tap on a row opens a sheet with where the item came from and how long ago, the checkbox, the title and the description (both editable, saved when you leave the field), and **Due**, **Labels** and **Source** (**Open source** for an item with a link). More than one source are listed under them. **Done** and **Remove** are at the bottom. A description can end with "Changed on <device> while apart: ...", which the sheet shows as it is.
- **Swipe.** Swiping a row left offers **Date** and **Remove**. **Date** asks for Today, Tomorrow, Pick a date or No due date and changes the date without opening the item.
- **Resolved today.** The end of the list has a collapsible **Resolved today** section with what was marked done today and the time. A phone that keeps its own list shows what you finished on the phone. A phone that reads a Mac's list shows what that Mac reports as resolved today. A removed item does not show here.

A row of chips above the list shows only the items with one label, and appears once an item has a label. Any open item can be edited, with its sources staying as they are, and the phone's agent lists an item with its edited title, description, due date and labels. With a Mac paired the phone changes its own copy and syncs it, so the list works the same when the Mac is away. A phone with no computer paired uses the same screen on its own data.

A name in an item's title or notes that is a memory page shows as a link on the iPhone too, and a tap opens that page. A memory page lists the open items that name it under **Inbox**, and a tap opens the item. The Mac finds the names, so a Mac that is too old to send them shows plain text and no list.

Labels sync with the other fields of an item, and a Mac or phone that doesn't know labels yet ignores the field. See [iPhone](/docs/iphone/).

## Where items are kept

Items, and the ids each automation has added (kept for a year), are in `~/.ironpet/ironpet.db`, in the `task_suggestions`, `task_suggestion_sources`, `task_suggestion_notes`, `task_suggestion_keys` and `task_suggestion_resolved` tables. Labels are the `labels` column of `task_suggestions`, a JSON array such as `["car","home"]`. Every change to an item, its notes and its sources is also copied into the change log (the `sync_*` tables), so an item that is done, removed or resolved stays there. The change log stays on this Mac and is not pruned yet. See [Your data](/docs/your-data/).

## Upgrading from an earlier version

The Inbox replaces the task list, the board and the GTD views (contexts, areas, someday, tickler, projects, waiting-for, goals and the weekly review). The upgrade (migration 590) drops the task tables with no export, so tasks from an earlier version are gone.
