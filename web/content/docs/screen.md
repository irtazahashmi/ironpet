---
title: Screen help
description: Ask your pet about a window or region, let agents search what you've seen, and let them operate other apps.
section: Features
order: 8
---

Your pet can look at your screen in three ways. Screenshot shortcuts open a chat about what you're looking at. Screen capture, off by default, keeps searchable text of the windows you use. Desktop control, also off by default, lets your agents operate other Mac apps; see [Desktop control](/docs/desktop/).

**Systems.** The tools that let an agent take a picture of the screen work on macOS, Windows and Linux (X11, and Wayland through the desktop portal). Screen capture, the searchable history, is done by the Mac server for its own screen, because its text comes from Accessibility and Vision. A server on Windows or Linux cannot read its own screen, so the desktop app on that computer reads the windows for it: UI Automation on Windows, AT-SPI on Linux. The desktop app on a Mac, Windows or Linux computer can also keep the history of its own computer on a server that runs on another computer (see [Screen history of a computer with a server elsewhere](#screen-history-of-a-computer-with-a-server-elsewhere)). Desktop control works on macOS and Windows and not on Linux yet. The two screenshot shortcuts below are in the Mac app and are not among the desktop app's shortcuts.

## Screenshot shortcuts

| Shortcut | What it does |
| --- | --- |
| <kbd>⇧⌥⌘G</kbd> | Captures the front window and opens a chat with the screenshot attached |
| <kbd>⌃⌥⌘G</kbd> | Captures a region you drag and opens a chat with it attached |

These need Screen Recording permission. You can change or turn off both shortcuts in **Settings → Keyboard shortcuts**; see [Using ironpet](/docs/using-ironpet/#keyboard-shortcuts).

Opening chat with text selected in another app, when Accessibility is already allowed, attaches that selection as a removable chip so you can ask about it without pasting.

## Screen capture

Screen capture is off by default. When on, ironpet reads the text of the window you're using through Accessibility, with no rules for particular apps, redacts secrets, and keeps what changed in `~/.ironpet/ironpet.db` for 30 days. The agents you run in ironpet search it with two MCP tools, `screen_search` and `screen_window`. Nothing leaves your Mac except through those tools. With the switch off nothing is read, and macOS shows no permission prompt.

Turn it on under **Settings → Screen**. macOS asks for Accessibility then. While it is not allowed, Settings → Screen shows "Accessibility: not allowed" with a link to Settings → Permissions. Screen Recording shows the same way once you turn on reading windows that have no text.

### What is read

Each capture is one walk of the focused window's accessibility tree. Static text, headings, text areas and text fields are read for their text. Controls such as buttons are read for their name only, so a toolbar's "Bold: off" is part of the tree but never part of a message's text. Password fields are read for their role and nothing else, and hidden elements are skipped.

A window with no readable text is skipped, unless you turn on the screenshot fallback. ironpet then screenshots that window, reads the text with Apple Vision on your Mac, and drops the image without saving it. Turning the fallback on asks macOS for Screen Recording.

### When

| Event | Capture runs |
| --- | --- |
| App switch or window focus change | 0.3 s later |
| Pause in typing | 0.5 s after the last key |
| End of scrolling | 0.4 s later |
| Click | 0.2 s later |
| Nothing else happened | Every 10 s, then 20 s, 40 s and so on up to 5 minutes while nothing changes |

The idle gap goes back to 10 s on the next key, click, scroll, app switch or window change, or when a capture finds something new. On battery the gaps are twice as long, and in Low Power Mode four times as long.

Captures are at least 0.2 s apart, and nothing is captured per keystroke. Key events are used only for timing. No key is read.

### What is stored

ironpet stores the redacted accessibility tree as hashed nodes. Each element is one row keyed by a hash of its fields and its children, so a subtree that didn't change is stored once, and a capture is a root hash. A capture that adds one message writes that message's nodes and the elements above it, about 1.3 to 3 KB.

- **Blocks.** Messages, mail rows and list entries (an article, a list item or a row) are recorded as they first appear: the app's own name for the block, its date, and whether it's new, edited or sent. A block seen in the last 7 days isn't new again.
- **Drafts.** Text you type into a field is kept as one draft per field, updated in place. Typing alone stores no capture.
- **Pages.** A window with no such blocks, and a screenshot read, count as one block, the page, and store the lines that are new, with two lines of context.

Text is searchable with SQLite FTS5. Captures stored by earlier versions are deleted when you upgrade.

### Redaction

Before storage, every capture goes through rules that replace each secret with `[redacted:<kind>]`. They cover:

- AWS, GitHub, GitLab, Anthropic and other `sk-` keys
- Stripe, Slack, Google, npm and SendGrid keys
- JWTs and private key blocks
- `user:password@` in URLs, and secret query parameters
- `password=`, `token:` and `.env`-style assignments
- Card and bank numbers
- Long random strings

The rules are patterns, so a secret in a form they don't know can pass through. The code has a hook (`CapturePrivacyFilter`) for an on-device privacy filter on write and on read, but no filter ships yet.

### Never captured

Whatever the settings say, ironpet never captures password managers and authenticator apps, the lock screen, private browser windows, or `file:`, `data:`, `javascript:`, `blob:`, `about:` and browser-internal URLs. Secrets in a page address (`code`, `token`, `key`, `sig` and others) are stripped.

### Settings

| Setting | Key | Notes |
| --- | --- | --- |
| Screen capture | `screenCapture.enabled` | Default off |
| Screenshot fallback | `screenCapture.ocr` | Default off. Reads windows with no text from a screenshot, on this Mac. Asks for Screen Recording when turned on |
| Apps never captured | `screenCapture.excludedApps` | Bundle ids or app names, also under **Never capture** in Settings |
| Retention | `screenCapture.retentionDays` | Default 30. Older captures, and the stored tree nodes no remaining capture uses, are deleted |

Pause capture from the pet menu or Settings. The **Screen** section of the ironpet window lists the latest captures (time, app, window and first lines) and searches everything stored. Settings has a **Delete all captures** button.

### Screen history of a computer with a server elsewhere

When the desktop app on a Mac, a Windows PC or a Linux computer is paired with a server on another computer, the server captures its own screen, and nothing of this computer is captured. Settings, Screen then shows a group **On this computer** with the switch **Keep screen history of this computer**. It is off for every pairing, and a new pairing finds it off again.

With the switch on, the app reads the text of the window in front, as the server does for its own screen, keeps what is new, and sends it over the paired, pinned connection to the server. The server stores it with the name of this computer, so a search on the server finds the text and names the computer, and the Screen section shows "on <computer>" next to each result. A hotel price read in a browser on a Windows laptop on Tuesday is found on Friday by asking what the hotel cost, with the app, the time and the laptop's name. The app also sends the active time: which window you used, for how long, counted only while you touched the keyboard or the mouse (a pause of more than 5 minutes ends the stretch at your last touch). The server adds it to the time ledger, so the journal and the time per project include this computer.

How each system reads the window:

- **macOS.** Accessibility, which macOS asks for the first time you turn the switch on. A window whose text Accessibility cannot read is skipped, because this computer sends no screenshots and runs no Vision text reading.
- **Windows.** UI Automation, with no permission to give. The app reads the window in front only when something changed, within 5,000 elements and 1.5 seconds. A program that runs as administrator cannot be read from an ironpet that does not, and neither can the lock screen. When a window gives no text and the server's setting **Read windows that have no text from a screenshot** is on, the app takes one picture of that window, reads it with the Windows text recognition and drops the picture at once. It is never written to disk. Browsers and private windows are never read from a picture.
- **Linux.** AT-SPI over the accessibility bus, with no permission to give. On X11 the window in front comes from the window manager, and on Wayland from the window events of the accessibility bus. Only apps that expose their text this way are read, which most GTK, Qt and browser windows do. There is no picture fallback, and on Wayland the app takes no screenshot through the portal for this. ironpet never changes your accessibility settings. In a session with no accessibility bus the group says so and nothing is read.

The group lists, by name, the apps it could not read in the last hour, newest first, each once. An app that gives no text to the system is never saved or sent as an empty capture.

What never leaves this computer: the text of password fields, windows of password managers (such as KeePass, 1Password, Bitwarden, KeePassXC and Seahorse) and other apps on the built-in list, system security prompts (the Windows User Account Control prompt and sign-in screens, polkit prompts on Linux), apps on the server's Never capture list, private browser windows (InPrivate, Incognito, Private Browsing), pages on denied hosts, local files and browser-internal pages, and anything while the screen is locked. The server stores nothing while its capture is paused, and the app reads nothing then. The app checks all of it before sending, and the server checks the apps, the private windows and the addresses again. Redaction of secrets in the text runs on the server, as for its own screen.

The app reads when something changed (a switch of app or window, typing that pauses, scrolling that stops, a click), and otherwise every 10 seconds, less often while nothing changes (up to every 5 minutes), and half as often on battery. It sends nothing when the text did not change. While the server cannot be reached, up to 200 captures and up to 200 active spans wait on this computer, and each goes once when the server answers. Past that the oldest are dropped, and the group says how many. Nothing waiting is saved to disk.

**A server on the same computer.** A Mac server captures for itself, so the app on that Mac reads nothing and the group is not shown. A server on the same Windows or Linux computer cannot, so the app reads for it. There is no switch in the group then: the Screen capture switch at the top of the page is the switch, and it is off until you turn it on. The group says whether the app is reading.

### The tools

Agents read captures through two MCP tools. Both return only stored, redacted text.

| Call | Returns |
| --- | --- |
| `screen_search(query, app?, since?, until?, limit?)` | Hits with capture id, time, app, window title and a short snippet |
| `screen_window(since, until?, app?, window?)` | The change list, per window (see below) |
| `screen_window(id)` | An outline of that capture's window. For a screenshot read, its text |
| `screen_window(id, root)` | One subtree, by ref |
| `screen_window(id, role, text?)` | The elements with that role |

The change list holds, per window, up to 30 lines for blocks that were new, edited or sent, or are drafts. Each line has the time (with UTC offset), the list it's in, its label, its date, the capture id and a ref, and the list ends with a count of the rest. On the first capture of a window everything visible is new, so the list holds the 30 newest by time, preferring entries that have a date, and counts the others. A window without blocks is one entry, the page.

`since` and `until` take `today`, `yesterday`, a date, an ISO 8601 time or an age such as `90m`.

## Desktop control

Desktop control, off by default, lets your agents read and operate other Mac apps through Accessibility, with approval for anything that sends, pays or deletes. It has its own page: [Desktop control](/docs/desktop/).
