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
| Write a reply, or rewrite a selection, in the message field | <kbd>⌃⌥R</kbd>. See [Fill this field](#fill-this-field) |
| Check your Inbox, alerts or active agents | Click your pet when it taps you, or open the ironpet window |
| Approve an action | Click **Allow** or press <kbd>⌘↩</kbd> on the bubble card |
| Move your pet | Drag it anywhere on your screen — it stays right where you leave it |
| Open Settings | <kbd>⌘,</kbd>, the Settings row in the sidebar, right-click your pet → **Settings…**, or the Dock icon |
| Run any action from the keyboard | <kbd>⇧⌘P</kbd> in the ironpet window opens the action picker. See [Keyboard shortcuts](#keyboard-shortcuts) |
| Change text size | **View** menu (<kbd>⌘+</kbd>, <kbd>⌘-</kbd>, <kbd>⌘0</kbd>; <kbd>⌘=</kbd> in the ironpet window) or **Settings → General → App → Text size** |
| Get a morning brief or evening recap | Open **Automations** (or ask your pet in chat) to schedule a `brief` or `recap` — built from data already on your Mac |
| Pair an iPhone | **Settings → Devices**: turn on the remote API and scan the QR code in the iPhone app. See [iPhone](/docs/iphone/) |
| Make your pet do tricks | Right-click your pet → **Actions** (wave, dance, zoomies, nap…) |
| Hide the pet (menu bar mode) | Right-click your pet → **Hide pet (menu bar mode)** or turn off **Settings → General → App → Show pet on screen**. Left-click the menu bar icon to open Chat; right-click for the menu and **Show pet on screen** |

When you open chat from an everyday app (like Mail, Slack or a browser), you can pick a specific project or choose **No project** for a general question.

## Keyboard shortcuts

**Settings → Keyboard shortcuts** lists every ironpet shortcut with what it does and its current keys. The rows sit in groups by where the shortcut works:

- **Anywhere.** The ten global shortcuts: open chat, ask about the front window or a region, fill this field, copy version, voice note, dictation, spoken message, meeting and desktop agent.
- **While listening.** Keys held only while ironpet records, such as <kbd>Return</kbd> to stop a voice note and <kbd>Esc</kbd> to cancel one.
- **Any IronPet window.** Settings, Quit, Close, New chat, the text size keys and the Edit menu.
- **Main window.** The action picker, the sidebar row keys and show or hide the sidebar.
- **Chat, Memory, Dashboard and Editors.** Find in chat, allow a request, search and back in Memory, back on a dashboard, and save or send in an editor.

Click a row's keys, then press the new keys. **Cancel** stops recording, and <kbd>Esc</kbd> is a key like any other on rows that allow it. The ✕ turns a shortcut off ("Off"). **Reset** appears on a row that differs from its default and restores it. **Reset all shortcuts…** asks first, then restores every row.

ironpet refuses keys that another shortcut already uses in an overlapping place, and says which one: "⌥⌘G is already used by Open chat". Chat, Memory and Dashboard never show together, so the same keys can do one thing in each. Letters, digits and punctuation need <kbd>⌘</kbd>, <kbd>⌥</kbd> or <kbd>⌃</kbd>. Return, Esc, Tab and the arrows can stand alone, except in Anywhere rows. A global shortcut that macOS already uses, such as <kbd>⌘Space</kbd> for Spotlight, is saved and shows a warning. The typing keys of the chat box, such as <kbd>Return</kbd> to send, are listed but cannot be changed.

**Go to sidebar row 1 to 9** stores only the modifiers: choose <kbd>⌃⌥</kbd> and <kbd>⌃⌥2</kbd> opens the second row. The Voice, General, Meetings and Desktop agent pages show their own shortcuts with a **Change in Keyboard shortcuts** link that opens this page on that row. Shortcuts of features that are off stay listed, with the feature named under them.

### The action picker

Press <kbd>⇧⌘P</kbd> in the ironpet window and type. The picker lists the actions that match, with their shortcuts on the right: go to a section or dashboard, new chat, find in chat, voice note, spoken message, dictation, ask about the front window or a region, meetings, the desktop agent, the text size, open Settings or one of its pages, copy version, check for updates and About. Actions of a feature that is off are left out. <kbd>↑</kbd> and <kbd>↓</kbd> move, <kbd>Return</kbd> runs the selected row and <kbd>Esc</kbd> closes the picker without running anything. With no text typed, the last actions you ran come first, and a recent action ranks above another match of equal score. The picker works only in the ironpet window. Rebind or turn it off under **Action picker** in the Main window group.

The keys are stored in `shortcuts` in `config.json`. See [Configuration](/docs/configuration/#shortcuts).

## Fill this field

On Windows the shortcut is <kbd>Ctrl+Alt+R</kbd>, and [the Windows page](/docs/windows#fill-this-field) lists what differs. Linux has no reply drafts.

Press <kbd>⌃⌥R</kbd> in any text field: a message box, a search box, a form field or a document. ironpet reads the text of the front window through Accessibility, asks your active agent for the text, and writes it into the field itself. There is no panel. While the agent works, an animated border runs around the field, or a small mark by the pointer when ironpet cannot find the field's frame. The agent writes in the language of the conversation and in your voice, using what memory, your tasks and recent screen text say about you and the people involved.

What the press does depends on what is in the field:

- **Empty field.** ironpet writes what you would most likely type there. In a chat or mail box that is a reply to the last message. In a search box it is a short query, one line with no greeting. In a form field it is the value the page suggests. ironpet reads the field's role, label and placeholder through Accessibility and the text around it.
- **Text, nothing selected.** The text is an instruction, such as "tell him yes but Friday is better". The reply replaces everything in the field, including the instruction.
- **A selection.** Only the selected part is rewritten in your voice. The rest of the field and the conversation are context, and the text around the selection stays as it was.

Press <kbd>Esc</kbd> or <kbd>⌃⌥R</kbd> again while the border shows to cancel. The field stays exactly as it was. The field is not touched until the answer is ready, and ironpet never presses send. If you type in the field or switch apps while it works, ironpet writes nothing and says so. When ironpet cannot set the text through Accessibility, it pastes it over the selection the way dictation does and puts your clipboard back, or leaves the text on the clipboard and says so. When no field has focus, it writes nothing and says so.

ironpet answers the last message of the conversation around the field. It opens collapsed messages and quoted text to read them, and closes them again. Screen-reader announcements, autocomplete lists and navigation are left out. When the last message needs no answer, such as an automated notification, or the page offers nothing sensible to put in the field, the overlay says "Nothing to fill in here" and the field stays as it was. The agent never writes an explanation into the field.

ironpet picks the tone from where you are: a chat app, an email, a document, or anything else. It decides from the app, the page address, the window title and the selection. A selection of 200 characters or more in an app that is not a known chat or email app counts as a document. The four tones are prompts in **Settings → Prompts**: Reply drafts for other text, chat, email and document. Edit or reset them there.

The read happens only when you press the shortcut and is not saved to screen memory. It works with screen capture off. Password fields are never read or written, and neither are windows of the apps on the never-capture list or password managers. A private browser window is skipped, and so is everything while capture is paused. A short message near the field says why when nothing was written.

Some apps, such as Rakuten Viber, do not give their messages to Accessibility. When Accessibility returns fewer than 300 characters of conversation, ironpet takes a screenshot of the focused window, reads the text on your Mac with Apple Vision and drafts from that text. The screenshot stays in memory, is never saved or sent, and is taken only after the privacy checks above pass. It needs Screen Recording access. Without it, ironpet says it cannot read the window. When the window holds no message to answer, ironpet writes nothing and says so.

**Your own voice.** Drafts follow your writing rules: short sentences such as "No greeting" or "Write in English with colleagues". Each rule belongs to one app, one website (a page in a browser counts as its site, such as `mail.example.com`, not as the browser) or all apps. A draft gets the rules that are switched on for its app or website, then the rules for all apps. Where the two disagree, the app or website rule wins. With no rules for a place, the draft uses the tone prompt for its kind only. The rules are kept in `~/.ironpet/writing-style.json` on this Mac.

With screen capture on, the draft also sees the last messages you sent in the same app (up to 10, from the same window or person first, then the newest), as examples of how you write. Nothing from a password manager, a never-capture app, a private window or a denied address is used. With screen capture off, drafts use the conversation and your rules only.

Drafts also know who you are. ironpet gives the agent your name, other names and email addresses from the About me page in memory, plus your Mac account name and the names in **Settings** under "Names in chat apps", and tells it that messages from those names are yours. It adds every fact pinned on the About me page, then your newest other facts up to 1,500 bytes. Notes about your current work, such as a project or a payment, stay out unless they name someone in the conversation.

With screen capture on, ironpet also learns rules from the messages you send, once a day. It groups your sent messages by app or website, and for each one with at least 5 messages and a new one since ironpet last learned from it, it asks the reply draft agent for up to 8 rules, marked as observed in sent messages. A new run replaces only the observed rules you have not touched. A rule you added, edited or switched off stays as it is. A rule you deleted is not learned again for that app or website, and neither is the old wording of a learned rule you edited. The same privacy rules apply: messages from a password manager, a never-capture app, a private window or a denied address are never sent.

ironpet also learns from how you change its drafts. With screen capture on, it keeps each draft it writes into a field, and when capture sees you send a message from that window within 30 minutes, it keeps the draft next to what you sent, if the two differ. A message that shares no word with the draft is a different message and is not kept. Once an app or website has 3 or more such edits since ironpet last learned from them, the daily run asks the reply draft agent what your changes have in common, with up to 20 of your newest edits there. If you shorten drafts and remove the greeting in Slack, a rule like "No greeting" appears for Slack, marked as learned from edits. The same checks apply as for sent messages: a rule you deleted is not learned again, and rules you added, edited or switched off stay as they are. When both kinds of learning find the same rule, it is marked as learned from edits. A rewrite of a selected part of a field is not kept. Drafts and edits stay in the screen capture database and are deleted with it, after the capture retention period or with Delete all captures in Settings.

With screen capture on, ironpet also keeps each run of the reply shortcut, so you can check a wrong draft. A run keeps the full prompt ironpet sent to the agent, the agent's raw answer, how it ended (written, no reply needed, or failed), the app and the time. **Settings → Writing style → Recent drafts** lists the latest 50 runs, newest first, with the app, the time and the draft or outcome. Click a row to read the prompt and the answer. Both are redacted as screen captures are, and a run in a private window, a never-capture app or a denied address is not kept. With screen capture off, nothing is kept. Runs are deleted with the screen capture data, after the capture retention period or with Delete all captures.

Writing rules replace the weekly style profiles. If you had edited a profile, the first start after the update turns its text into one rule for all apps, marked as added by you. Profiles you never edited are dropped.

**Settings → Writing style** lists your rules. The header counts the rules the list shows. Type in the search field to find a rule by its words or by its app or website. The menu beside it filters the list: pick an app or website to see its rules followed by the rules for all apps, as a draft there follows them, or pick All apps only. The menu lists only the apps and websites that have a rule, switched on or off. Add Rule… also offers the apps and websites you sent messages in while screen capture is on.

A Windows computer whose desktop app sends screen history to the server teaches the same rules: the daily run reads messages sent from Windows apps and the edits you make to drafts written there. See [Windows](/docs/windows/).

Each rule shows where it applies and where it came from: Added by you, Learned from edits (ironpet saw how you changed its drafts before sending) or From messages you sent. A rule ironpet learned that you changed is marked edited. Click the text to change it and press <kbd>Return</kbd> or click away to save. <kbd>Esc</kbd> puts the old text back. The switch pauses a rule: it stays in the list and drafts leave it out. The trash button deletes it, and ironpet remembers the deleted text for that app or website so it does not learn the rule again.

**Add Rule…** asks for the text and where it applies: all apps, an app or website from the list, or Another website, where you type a host such as `mail.example.com`. When the list is filtered, the new rule starts with that app or website.

Change or clear the shortcut in **Settings → Keyboard shortcuts → Fill this field**. It needs Accessibility access.

## Inside the ironpet window

The sidebar keeps everything tidy in one place:

- **Chat** — talk to your assistant (type, dictate, or attach your screen). See [Chat](/docs/chat/).
- **Inbox** — action items from meetings and messages flagged by watchers, waiting until you mark them done. See [Inbox](/docs/inbox/).
- **Transcripts** — past meetings with summaries, transcripts, and **Ask** (with your pet's name). See [Meetings](/docs/meetings/).
- **Timeline.** A written journal of what you did each day, with a day picker and a Summarise menu. Agents read it with the `journal_get` tool. See [Journal](/docs/journal/).
- **Memory** (brain icon) — editable pages about you, your projects and the people you work with. See [Memory](/docs/memory/).
- **Automations & Actions** — break reminders, recurring checks, morning briefs and background watchers. See [Automations](/docs/automations/).
- **Custom dashboards** — any mini app you asked your pet to build appears as its own row in the sidebar. See [Dashboards](/docs/dashboards/).
- **Agents & Alerts** — watched coding-agent sessions plus GitHub/Sentry alerts (hide these anytime if you don't use coding agents). See [Agents](/docs/agents/) and [Alerts](/docs/alerts/).
- **Notifications & Screen** — recent pet bubbles and opt-in screen captures.

The window stays open on every section when you switch apps, and when you open Settings, so you can glance at it alongside your work.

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

Press <kbd>⌘,</kbd> to open Settings in its own window: General, Permissions, Memory, Inbox, Prompts, Writing style, Automations, Integrations, Voice, Meetings, Usage, Screen and Devices. Everything is stored locally in `~/.ironpet/config.json`; see [Configuration](/docs/configuration/).
