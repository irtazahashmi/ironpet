---
title: Memory
description: How your pet learns about you, your projects and the people you work with, and how to see and edit what it keeps.
section: Features
order: 9
---

Your pet learns about you, your projects and the people you work with without being asked, and every new chat starts with what it knows. Chats are saved and can be reopened, and when you ask "what did we decide about…" it searches past chats, meetings and notes. You can see every page it keeps in the Memory section of the ironpet window or the phone app, and change or delete any of it.

**Systems.** Memory and its learning from chats run in the server on macOS, Linux and Windows. The screen text that the learning also reads comes from screen capture, which is on macOS only.

## What your pet keeps

Memory is a set of pages in `~/.ironpet/ironpet.db`: one for you, one per person, one per project, and one for anything else your pet is told about, such as an organization, a topic or a tool. A page holds dated claims, such as "Prefers pnpm over npm", each with the day it was last said and where it came from (a chat, a meeting or an automation).

A project is its git repository, identified by its `origin` remote, so every worktree and clone of a repo shares one page. A folder without a remote has its own page.

A note goes on the page of what it is about, which can be a project, an organization, a topic or a tool, not only the repo a chat ran in. A ticket, issue or PR is never a page of its own: its facts go on the project it belongs to, with the reference kept in the note. A note that only says where one task stands, such as a PR waiting for review, is not kept.

Once, after updating, your pet moves notes it had filed under a repo to the page they are about, and logs each move so it can be undone.

## How it learns

Once an hour (`memory.digestMinutes`, 60 by default), ironpet reads what is new since the last pass and sends it to the agent that already had it. Each source has its own switch in Settings → Memory → Learning:

- with **Learn from chats** on (`memory.reflect`, on by default), each chat's new messages go to that chat's agent, and an automation's answer goes to the agent that ran it,
- with **Learn from meetings** on (`memory.learnFromMeetings`, on by default), a meeting summary written since the last pass goes to the summary agent,
- with **Learn from the screen** on (`memory.learnFromScreen`, off by default, needs screen capture on), the text of new screen captures goes to the learning agent too.

When the last pass failed, Settings → Memory → Learning shows "The last pass failed:" with the reason, while at least one of the sources is on. The line goes away after a pass that works. A run that had nothing to read leaves it as it was.

With several Macs paired, the pass runs on the [job host](/docs/iphone/#job-host) only. Chats from your other devices, such as a message you wrote on the iPhone, reach it after the next sync and are read in its next pass. The other Macs and the phone run no pass of their own.

Merging long pages and the one-time re-sort run while any of the three is on.

Screen text and merges go to the chat's agent, since it already reaches captures through its tools. If you pick an agent in Settings → Memory → Agent, they go only when that is the chat's agent. Automation answers are read when they arrive, by the agent that ran them. Telegram chats count as chats.

Claude Code uses its cheap `haiku` model for a pass, and other agents use their default. Each pass shows as Memory in Settings → Usage.

The agent answers only with the claims it would save, the people, organizations, projects, tools and topics the text names (at most 10 a pass), and the links it states between them. It gets no tools and a scratch folder, and every permission request is refused. ironpet checks each claim, drops any that holds a key, token or password, and saves the rest.

- **Replacing and refreshing.** Every pass sees the existing facts of the pages the text touches. A restated or near-duplicate fact refreshes the existing note's date and sources instead of adding a copy. A newer claim that makes an older one wrong replaces it; the old claim leaves the page and stays in its history.
- **Facts that don't change.** A fact about you that won't change, such as your name, birth date and place, your family and your citizenship, is pinned on your page. If you unpin such a fact, or edit it while it is pinned, your pet never pins it again on its own, in either wording, on any Mac you sync with.
- **Work or personal.** Each note on your page is marked as about your current work (a project, organization, tool, issue or PR, or money) or not. Notes saved before this was added count as not work.
- **Merging facts.** A page that holds more than 30 claims (`memory.maxClaimsPerEntity`) is merged by the chat's agent: its oldest unpinned facts are combined into fewer. A pinned fact is never merged.
- **Who you are.** Each pass also looks for your own name, display names and email addresses: the mail accounts you are signed in to, your name in a meeting, a chat app or a calendar, and what you tell ironpet about yourself. They become the name, aliases and addresses of **About me**, so a later mention of any of them lands there. A first name alone counts as you only when no person page has it too. When a chat names you by your full name or an address and a person page has it, that page is merged into **About me** with its facts and links. A one-word name such as "Sam" merges only when no other person page fits it. Screen text and meeting summaries never merge a page. **About me** shows the name, aliases and addresses Ghost learned. Remove a wrong alias or address with its × button, and Ghost does not learn it again.
- **Your family.** When a chat or your screen says who is in your family or close to you (a spouse or partner, a child, a parent or a sibling), the pass links that person's page to **About me** with what they are to you, such as son or wife, and a chat also pins a fact on your page that names them and says how you are related, such as "Has a son, Leo." Facts about them, like "Plays chess on Tuesdays", go on their own page. Family ties between other people are not kept.
- **Ambiguous names.** When a name fits two people, ironpet asks you in the alerts rather than guessing which one it means.
- **Other people's words.** Meeting summaries, screen text and automation answers hold what other people said or wrote, or what was on screen, so they never see your own page (**About me**), add facts to it or merge a page into it. They can only add your own name and addresses, and screen text can link a family member to **About me**. They can replace an existing fact on another page only when they give both a reason and an exact quote from the text as evidence.
- **Repeats.** An automation answer that is its quiet reply, or the same as last time, is skipped.

Turn off each source with its switch in Settings → Memory. A meeting summarised while **Learn from meetings** is off, or text that went to an agent other than the one you picked, is never read later, also after you turn the switch back on. When you update from a version with one switch, **Learn from meetings** takes the value **Learn from chats** had.

## In chat

Every new chat starts with up to about 4 KB of your own claims, 6 KB of the current project's and 2 KB about people (the people the first message names, then the most recently noted). Pinned claims on your page come first and are always included, so newer notes never push them out. The rest are added newest first, and only whole claims.

Before each user turn in a chat, ironpet also automatically recalls the most relevant memory claims for your message (up to `memory.autoRecallTokens`, 400 tokens by default) and passes them to the agent as context for that turn without changing your message in the chat history. Empty or trivial messages are skipped, and you can turn this off with `memory.autoRecall: false` or `memory.autoRecallTokens: 0`.

Say "forget that I use pnpm" and your pet removes the claim and tells you what went. The removed claim stays in the page's history until you undo it. When your pet answers from memory, it says so visibly so you can spot anything wrong; when it corrects an outdated or wrong claim, it calls `memory_remember` with `replaces` and `reason`, moving the old claim into the page's history.

### Memory tools

The agent in a chat can use these tools:

| Tool | What it does |
| --- | --- |
| `memory_remember` | Saves a claim, optionally replacing outdated claims on the same page (`replaces`, `reason`) |
| `memory_forget` | Removes a claim |
| `memory_merge` | Folds duplicate pages of one type into one (`keep`, `merge`); see [Merging pages](#merging-pages) |
| `memory_page` | Reads one page with its claims and where each came from |
| `memory_links` | Lists how a page links to others |
| `memory_search`, `memory_get` | Look up past chats with any agent (your messages and your pet's, not tool output), meeting summaries and transcripts, claims, and your screen captures when screen capture is on |

Only `memory_merge` asks for approval, because it can't be undone. The others run without asking when the agent names ironpet's server: they only write claims, and a forgotten claim is kept in history.

An automation running in its own session can use these tools too, but its claims are marked as coming from it, never go on your own page, and it can neither forget claims nor merge pages. A [background job](/docs/automations/#background-jobs) has them like your chat.

## The Memory section

The Memory section sits in the ironpet window after Automations, with the brain icon. It's also on the phone, under More, and the Mac and the phone use the same list, search and page code.

It lists every page that has a fact or a recorded mention, in alphabetical order by name (case and accents ignored), with chips for People, Projects, Organizations, Topics and Tools, and a search over names, aliases, identifiers and fact text (case and accents ignored).

A person, organization, project, tool or topic your pet sees in a chat, a meeting summary or on screen gets a page at its first mention, even before any fact is filed on it. Such a page shows "Mentioned in N places, no notes yet" and lists the sources. A person appears in the list from their second mention.

A page shows its facts (pinned first), the facts it replaced under **Earlier**, and its links grouped by type. **About me** lists your family first under **Family**, each with what they are to you, and a family member's page says so under its name, such as "Your son". On a page on the Mac you can (on iPhone you can browse, search, add notes, edit, pin and forget):

- **Rename** a page using the pencil icon in the page header. The previous name stays as an alias so future mentions still land on the page, whole-word mentions in its facts are updated (with previous wordings kept under **Earlier**), and links from other pages show the new name. **About me** is the exception: the pencil sets your name, the old name is dropped rather than kept as an alias, and Ghost does not learn it again.
- **Merge** another page of the same type into the current page using the merge icon in the page header (even when the automatic duplicate banner didn't catch it, such as `GTA 6` and `Grand Theft Auto VI`).
- **Add** a new fact with **Add fact** in the Facts header.
- **Edit** a fact inline by hovering it and clicking the pencil icon (or right-clicking it). The previous wording moves under **Earlier** and keeps the fact's pin state and sources.
- On iPhone, the **+** in the Memory list's toolbar adds a note: you type a page title and the note, and a new title makes a new page. On a page, **Add note** in the menu adds the note as its last fact, and **Edit** (swipe a fact left, or press and hold it) changes its text. A note is one line of at most 240 characters. A note already on the page, ignoring case and spaces at the ends, is refused. These work with no Mac: the note saves on the phone at once, survives closing the app and reaches your Macs at the next sync. An edit forgets the old fact and adds the new one, as on the Mac, and keeps its pin. If you edit the same fact on the phone and the Mac while they are apart, both new texts end up on the page.
- **Pin** a fact, so it can't be replaced. A replacement is added beside it instead.
- **Forget** a fact (using the hover trash icon or right-click menu), or every fact on the page.
- Click a source chip under a fact to open the meeting or screen capture it came from.
- Click a link to open the linked page. The title row keeps the trail, and <kbd>Esc</kbd> or <kbd>⌘[</kbd> goes back.
- Copy the page's id with the copy button under the date, to paste in a chat or a note.

### Merging pages

When a page may be another page of the same thing, a banner on it names the other pages and their fact counts. For people that means the same first name; for other types a name, alias, acronym or spelling variant, such as "Rabbit Checkout" and "rabbit-checkout".

Its merge button asks you to confirm, then moves their facts and links onto the page you are on, keeps their names as aliases of it so a later note about that name lands there, and removes them. Facts keep their date, sources, pin and where they came from. The merge runs in one transaction, so a failure leaves every page as it was, and it can't be undone. Pages of any type merge, but only with pages of the same type. The one exception is a person page that is you, which merges into **About me**.

An agent does the same with `memory_merge`, and a terminal with:

```bash
IronPet memory merge <keep> <other>...
```

The command needs the app running and prints the result as JSON.

### Clean up

**Clean up** (Mac only) proposes moving notes to the page they're about, merging near-duplicate facts on the same page, merging pages that name one thing, creating organization pages, and deleting pages that are empty or are tickets. It asks the agent set in Settings → Memory when one is available. You approve or skip each proposal, a skipped one is not offered again, and nothing changes before you approve.

Project notes from a chat that named no project wait for it instead of landing on the chat's folder page.

## Settings → Memory

- The three learning switches (**Learn from chats**, **Learn from meetings**, **Learn from the screen**), and the agent, model and interval (every N minutes) they use. The agent, model and interval are greyed out while all three switches are off.
- A button that opens the Memory section.
- **Export to Markdown** writes a copy of every page to `~/.ironpet/memory-export/` and opens it. Nothing reads that copy back.
- **Forget Everything…** deletes the claims, links, their index, the old note files and the Markdown copies after you confirm, and blanks the facts in the change log. A paired phone that already received those changes keeps their text until it applies the deletes. Chats and meetings stay.

The memory settings keys are listed in [Configuration](/docs/configuration/#memory).

## Earlier notes

Notes from earlier versions, in `~/.ironpet/memory/` (`me.md`, `people.md` and `projects/`), were moved into the database once, on the first launch of this version. Those files stay where they are and are not read again; you can delete them.
