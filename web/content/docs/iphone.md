---
title: iPhone
description: Pair an iPhone to see your pet, chat, answer approvals and check your Inbox away from the Mac.
section: Features
order: 14
---

A paired iPhone reaches the same ironpet state as the Mac: one chat, one Inbox, the same agents and alerts. You pair it in **Settings → Devices** on the Mac. The remote API that makes this work is off by default.

There's no public cloud involved. The phone talks only to your Mac, over your Wi-Fi or Tailscale.

## Pairing

1. Install **IronPet** from the [App Store](https://apps.apple.com/us/app/ironpet/id6837698861). It needs iOS 17 or later.
2. On the Mac, open **Settings → Devices**, turn on the remote API, and leave the page open. It shows a pairing code as a QR code and a copyable `ironpet://` link. The code works once, for five minutes.
3. On the phone, scan the code or paste the link. Allow the device when your pet asks on the Mac.

You can also start from the phone. In **More → Settings → Paired devices**, tap **Pair a computer**. The sheet lists the Macs on your network that have the remote API on. Tap yours. The phone and the Mac then show the same six digits. If they match, click **Allow** on the Mac. If they differ, click **Deny**, because something else answered.

If the Mac is not in the list, for example because you reach it over Tailscale, tap **Mac not listed? Enter its address**, type the Mac's name or address (the port defaults to 47380) and tap **Continue**. The phone shows an eight character code and a link. On the Mac, open **Settings → Devices**, press **Pair with a code…** and type the code or paste the link. The Mac shows its Allow prompt with the six digits only after that, and drops a request nobody typed a code for after two minutes.

Revoke any device from the same Settings page. To pair more Macs or phones, see [Several devices](#several-devices).

## Try the demo

No Mac at hand? **Try the demo** at the bottom of the pairing screen opens every tab with sample data: a pet that needs you, a chat with a command waiting for Allow, an Inbox, agents, alerts, automations, meetings, memory and screen text. Buttons work: Done clears an Inbox item, Allow runs the sample command, and a message you send gets a short canned reply. A **Demo** strip stays at the top of every tab.

The demo runs entirely on the phone. It sends nothing over the network, asks for no Face ID, and leaves no pairing, chat history or files behind. Tap **Exit demo** in the strip, in More → Settings or in the Device sheet to go back to pairing. Closing the app also ends it.

## What the phone shows

The phone has five tabs: Pet (with Today), Chat, Inbox, Agents and More. More holds Alerts, Automations, Meetings, Screen and Settings, plus your [dashboards](/docs/dashboards/#on-the-iphone) and [Memory](/docs/memory/#the-memory-section).

- **Chat.** Messages land in the chat that's open on the Mac and are marked "iPhone". A long chat opens on its newest messages and loads older ones as you scroll up. **Find in chat** counts matches in the whole chat through the Mac, and stepping to an older match loads the messages down to it; with an older Mac it searches the messages the phone holds. The Mac doesn't read them aloud. **Chats** in the chat menu lists the Mac's saved chats, including those synced to it from your other devices. The chat open on each device carries that device's icon and name. A chat that runs on another device opens read-only, with "This chat runs on <device>. Continue it there." and no **Open on Mac**. When background subagents, shells, monitors, workflows or jobs are active, a pill above the input opens the **Background work** sheet where you can inspect output, stop shells, workflows or jobs, and clear finished rows.
- **Attachments.** The attach button in the chat input offers Photo, File and Take Photo. Take Photo opens the camera and attaches the picture you confirm like a library photo. It does not appear on a device with no camera. If camera access is off, tapping it shows how to turn it on in Settings, with a button that opens the app's Settings page.
- **Approvals.** The phone can answer Allow / Deny, chat forms and a dashboard's request for capabilities (Approve / Deny on the dashboard), so treat a paired, unlocked phone like your Mac.
- **Voice.** With [voice notes](/docs/voice/#voice-notes) on the Mac, the phone can stream dictation into the chat, and in voice mode it plays [spoken replies](/docs/voice/#spoken-replies) on the phone.
- **Voice mode.** The chat input has two voice buttons. The microphone to the right of the field dictates. The waveform inside the field starts voice mode when the field is empty, and turns into Send once you type or attach something. The microphone is off while voice mode runs. The phone listens, decides on the phone when you stopped talking, and sends the message to the primary chat with no second tap. A pause of 2.5 seconds after you speak ends the message. Voice mode stays on until you tap the waveform button again (it shows a stop square): 20 seconds of silence only ends that turn and listening starts again, and so does a sent message once its reply is read. In voice mode the phone reads the whole reply, sentence by sentence as it is written, and the agent is told to keep it very brief. A message you type or dictate is not read, and the speaker button below a reply reads it in full on request. Turning voice mode off, tapping the microphone or typing stops a reply that is playing. Tapping the button sends nothing partial. These are the same defaults as the Mac's [spoken messages](/docs/voice/); the phone does not read your Mac's `voiceMode` settings yet.
- **Action button, Control Center and lock screen.** On iOS 18 and later, Shortcuts and lock screen / Control Center controls offer two actions without unlocking or opening the app (iOS 17 has no shortcut or control; voice mode needs the app to be paired with your Mac, the recording does not):
  - **Start voice mode** starts listening, and listening and the spoken reply continue while the screen is locked or another app is open. A Live Activity on the lock screen and in the Dynamic Island shows that IronPet is listening, with a Stop button. When listening cannot start, a notification says why: not paired, Mac not reachable, or microphone not allowed.
  - **Start IronPet recording** starts a room meeting recording (Action button, Control Center or lock screen). A second press or **Stop** in the Live Activity ends it. It works on a phone that runs on its own, where the phone makes the meeting, and when the paired Mac is offline, where the audio is sent later. See [Record the room with the iPhone](/docs/meetings/#record-the-room-with-the-iphone).
- **Memory.** Browse and search every page from the Mac, and pin or forget facts. Inline editing, adding facts, renaming and merging pages are done on the Mac.
- **Inbox.** The Inbox tab shows the same list as the Mac. **Done** and **Remove** work on either, and **+** adds a task and **Edit** changes one: title, description, due date and labels. Chips above the list filter by one label (see [Inbox](/docs/inbox/#on-the-iphone)). When the Mac runs an older version that doesn't serve the Inbox, the tab is empty instead of showing an error.
- **Automations.** Automations created or changed from the phone always wait for **Approve** on the Mac, even with auto-approve on. A phone that runs on its own lists the automations of your Macs read-only, each with the Mac that runs it. It never runs one. See [Where an automation runs](/docs/automations/#where-an-automation-runs).
- **Meetings.** The phone can read summaries and transcripts, after Face ID or your passcode. **Record** in the top left records the room through the phone's microphone. The phone or your job host turns the recording into a [meeting](/docs/meetings/#record-the-room-with-the-iphone), as **More → Settings → Meeting processing** says (see [Where a meeting is processed](/docs/meetings/#where-a-meeting-is-processed)). It can also stop a recording that runs on the Mac. A phone that runs on its own plays the audio of your meetings once it has synced from a paired Mac, and the Mac has the phone's recordings the same way. A paired phone that is a remote only never receives audio. **Upload** in the top left sends an m4a, mp3 or wav file to the Mac, which imports it as a [meeting](/docs/meetings/#import-an-audio-file). You can also pick **IronPet** in the share sheet of Voice Memos, Files or another app. The file waits on the phone until the Mac is reachable, continues where it stopped when the connection drops, and the phone deletes its copy only after the Mac has the whole file. Sending happens while the app is open. The limits are the Mac's: 4 hours and 1 GB.
- **Screen text.** Reading screen captures on the phone needs an extra per-device switch on the Mac (**Settings → Devices → Screen text**).
- **Records.** Tapping a record id in chat, such as `meeting_9f3c1e`, opens that record's details.

Meetings and screen capture can only be turned off from the phone, never on.

## One app, on the phone or on a computer

The app is the same with or without a computer paired. The tabs are Pet, Chat, Inbox, Agents and More, and a fresh install asks for nothing before showing them. Where a chat runs is the only difference. A chat from a computer talks to that computer's agent while it is reachable, and a chat from the phone talks to the agent on the phone.

The agent on the phone calls Claude (the default, `claude-sonnet-5-5`), OpenAI or any server that speaks the Chat Completions format directly, with your own API key, so it works when the Mac is asleep. Add the key and pick the model in **More → Settings**, at any time. Without a key, a chat on the phone says it needs one and links to Settings. A chat on the phone looks and works like one on a computer, except that its Attach menu offers Photo and Take Photo but no File, because the agent on the phone reads photos and no other files. The phone shrinks each photo to at most 2048 pixels on the long side before the model sees it. Chats on a computer need no key. Without a computer, chats on the phone work alone.

The agent on the phone can add and read Inbox items, read memory, read your calendar, add reminders, fetch public web pages and tell the date. Coding, repositories and the Mac's screen need the agent on a computer, and the phone agent says so. What you type to it goes to the provider you picked.

**Pairing a computer.** Without a computer, the Pet tab shows the pairing steps, and **More → Settings → Paired devices** pairs one at any time. Pet, Agents, Alerts, Automations, Dashboards and Screen come from a computer, so without one they say so. Inbox and Memory show the phone's own copy, which syncs with every paired computer, and they show it too when the computer you use does not answer. Automations and Dashboards do the same, read-only (see [dashboards](/docs/dashboards/#on-the-iphone)). **Try the demo** in the same Settings screen opens every tab with sample data. A phone updated from an earlier version keeps its pairing, and a phone that ran on its own keeps its chats, meetings, memory, inbox and key. A key and model set on the old **Phone agent** screen are now in Settings, and items it queued for the Mac go to the Mac's Inbox when the Mac answers.

**The old setup steps.** Apps, Voice, About you and the pet are settings now. With **Phone agent** on, **More → Settings** has app connections (Composio), the speech model downloads, dictation language, spoken replies and **Keep voice ready**, a pet picker with its name, and the About you questions. **Save to memory** under the questions writes the answers as memory pages. Nothing downloads until you tap it. **Speech model** offers Parakeet Ultra and, once you have downloaded it from its own row (about 630 MB, with progress, size and **Remove**), Whisper Large v3 Turbo, which is better for Serbian and Croatian. Parakeet is the default. Switching releases the other model's memory, and the first Whisper load on a phone shows "Preparing Whisper for this device…" while Core ML compiles it. The app loads the downloaded speech models when it opens and when it comes back to the front, so the first voice message does not wait for them. **Keep voice ready** (Off, 1, 5, 10, 30 minutes or 1 hour, 10 minutes by default) keeps the app alive in the background for that long after a voice message or voice mode, with the microphone muted and every sample dropped, so the model stays loaded. The orange microphone indicator stays on meanwhile. When the time is up, the audio session ends and the model is released. Off stops everything when the message ends.

**The phone agent switch.** The agent on the phone is off until you turn on **Phone agent** in **More → Settings**. Turning it on shows the provider, the API key and the model. A phone that ran on its own before this version starts with it on, and a phone that was only a remote starts with it off. With it off, a new chat starts on the computer, and the phone agent is not offered.

**Starting a chat.** **Chats** in the chat menu lists the chats of every device with their device label. **New chat** asks where the chat runs when there is more than one choice: the agents of the computers that answer, with the computer's name, and the phone's agent when it is on. With one choice it starts there without asking. **New chat on this phone** starts a chat on the phone's agent. A chat on another device that is not reachable opens read-only with the reason.

## Running on the phone alone

The chats, meetings, inbox and memory are in one database in the app's storage, left out of backups. It also keeps a log of every change to them, with an id for this phone, for sync between your devices; the log never holds recordings (the phone keeps a compressed copy of each recording it makes, in its own storage and out of backups, and sends it to your Macs), and it holds a voiceprint only encrypted under a key of this phone. Memory is kept the way the Mac keeps it: pages of short facts, one per line the agent writes, so a page made on either device is the same page on both. An automation synced from your Mac runs only on the Mac. A phone updated from an earlier version moves its data into the database at the first launch.

A phone paired with a Mac syncs with that Mac whenever it can reach it: when you open the app, every minute while it is open, and a couple of seconds after you or the phone's agent change something. It can sync with more than one Mac; see [Several devices](#several-devices). An inbox item added on the phone shows in the Mac's Inbox, memory written on either device shows on both, and the Mac's automations and dashboards come to the phone. When both devices changed the same item while apart, a change to a different field is kept from each, and for the same field the later change wins. A delete wins over changes made before it, on both devices. Chats sync too, as [Chats on several devices](#chats-on-several-devices) describes. So do meetings: see [Meetings on several devices](/docs/meetings/#meetings-on-several-devices). Voices you name in a meeting sync too, so the phone recognises the people your Mac has learned and your Mac recognises the ones you named on the phone. Voices go to your paired devices and nowhere else, and forgetting a voice forgets it on all of them. A phone that never paired with a Mac keeps everything to itself.

- **Agent.** Add an API key for Anthropic, OpenAI or any server that speaks the Chat Completions format at a base URL you type, and pick a model. Meeting summaries can use a different provider and model from the chat. Keys stay in the phone's Keychain and go only to their provider.
- **Apps.** Sign in to Composio, or paste a Composio API key, then connect Gmail, Calendar, Slack and more. Ask "what did Anna email me today?" and the agent reads your mail. Sending, posting, deleting or paying asks first, unless you change that under **Sending and posting** below.
- **Sending and posting.** In **More → Settings**, under the phone agent, **Ask before sending** (the default) shows a permission card before an action that sends, posts, deletes or pays. Reads never ask. **Don't ask** runs those actions with no card, so the agent can send email and post messages without confirmation. Turn it on only if you accept that. Tools on a computer ask in both modes. **Always allow** on a card remembers that one Composio action, or that one tool of that computer, by its exact name, and the same call runs without a card from then on. A card that covers several actions remembers each of them, and a later call runs without a card only when every action in it is allowed. **Always allowed** in Settings lists them; swipe a row and tap **Remove** to make it ask again. The mode and the list stay on this phone and do not sync. Voice mode and the Action button follow the same settings as the chat.
- **Settings.** **More → Settings** changes providers, models, app connections and paired computers.

Coding agents, repositories, the Mac's screen and desktop apps need a computer. Voice without a Mac, and meeting recording with a transcript, speaker labels and a summary on the phone, are not available yet.

## Several devices

You can pair any number of Macs and phones. Each device keeps its own copy of the inbox, tasks, notifications, memory, agents, automations, dashboards, chats and meetings, and syncs it with the devices it is paired with. A meeting's audio syncs too, compressed, so every device can play it; the device that recorded it keeps the original recording. Each device deletes its own audio once a meeting is older than **Keep recordings** (Settings, Meetings: 7 days, 30 days, 90 days or Forever, 30 days by default), and the choice syncs; the meeting, transcript and summary stay. See [Keep recordings](/docs/meetings/#keep-recordings). Named speaker voices sync the same way, so a meeting your phone transcribes recognises the people your Macs know. Audio and voices go only to the devices you paired, and a meeting is transcribed once, on the device **Meeting processing** names.

- **Mac with Mac.** On the first Mac, open **Settings → Devices**, turn on the remote API and press **Copy pairing link**. On the second Mac, open **Settings → Devices**, press **Pair…** next to **Pair with another Mac**, paste the link and press **Pair**. Press **Allow** when the first Mac's pet asks. The second Mac then syncs with the first right away, every minute, and a couple of seconds after it changes something. The first Mac does not run the sync back, and it cannot also pair to the second one. With the pairing, the second Mac gives the first a token for itself, so each Mac can send messages into the other's chat sessions. **Remove** or **Revoke** on either Mac ends both tokens.
- **Phone with several Macs.** A phone that runs on its own pairs with each Mac from its Settings: open the chat menu, then **Settings**, and under **Paired devices** tap **Pair a new device**, then scan or paste that Mac's code. It syncs with every Mac in the list. A phone used as a remote also keeps several Macs, but shows one at a time: open the Device sheet with the gear button on the Pet tab and tap a Mac under **Paired devices** to use it. It keeps no data and syncs nothing.
- **Changes travel through the devices in between.** A device syncs only with the devices it paired with. A change still reaches the others: when your phone is paired with Mac A, and Mac A with Mac B, an inbox item added on the phone reaches A at the phone's next sync and B at A's next sync with B, marked as made on the phone. A Mac that only answers the other one gets that Mac's changes at its next sync, within a minute.
- **A new device gets the whole history.** The first sync of a newly paired device brings everything the other device has, including what that device got from others, in pages.

An iPhone shows under its model name, such as "iPhone 16 Pro", because iOS gives apps only "iPhone" as the device name. The phone can rename itself in Settings, under **This device**, with **Name**. The Mac's Devices page and the session labels show the new name after the next sync. Clearing the field brings the model name back. 

Each device lists itself and the devices it paired with, not the whole set. On a Mac, **Devices paired with <name>** in **Settings → Devices** lists the phones and Macs that paired to it, then the Macs it paired to (**Paired from this Mac**). On a phone that runs on its own, the list is under **Paired devices** in Settings. Each device shows **Reachable** when its last sync with that one worked in the last 2 minutes, and **Unreachable since** the time of that sync otherwise, for example "Unreachable since today 09:12". A device that never synced shows **Not reached yet** on the Mac and **Not synced yet** on the phone.

To stop syncing with a device, remove it:

- On a Mac, **Revoke** a device that paired to it, or **Remove** a Mac it paired to.
- On the phone, swipe a Mac in the list and tap **Remove**.

The two devices no longer sync, and data they already synced stays on both. The other device forgets this one the next time the two can reach each other: a Mac you removed from another Mac or from a phone is told at once when it answers. A Mac that cannot be reached is told later: the Mac or phone you removed it on asks again at launch and every minute until it answers. A device that a Mac revoked learns it at its next request to that Mac and drops the Mac from its own list.

A phone paired with one Mac before this version keeps that Mac, with no new pairing.

### What merges when two devices pair

Devices that were used apart each have their own data. The first sync of a new pair sends everything both ways, and records with different ids are all kept: chats, inbox items, meetings, notes, automations and dashboards. A few things exist once, so pairing merges them instead of keeping two:

- **The pet.** Name and character are one shared pet. If both devices had one, the one changed last wins on both. Each Mac keeps its own agent 1 and its own model setup, and another Mac's agent 1 does not show as a second pet or agent. A phone paired with a computer does not ask for a pet when you turn on **Phone agent**, and its sessions show the shared pet. A phone that picked its own pet before this version gives way to the computer's pet on the first pairing. A phone with no computer still picks its own.
- **The page about you.** The phone's About-you answers and the Mac's page about you become one page with the facts of both. Old "About me: …" pages on the phone move into it. Two pages with the same id keep the aliases and email addresses of both devices. An alias you remove on one device stays removed on the others, even if one still lists it.
- **Agents.** Two agents with the same name and the same setup (agent program, model, instructions, permissions and voice) become one. The one with the lower id stays on every device, and its chats and automations move to it.
- **Automations.** When both devices made an automation under the same id, the definition changed last wins as a whole, with its host, and the other one does not mix in.

What does not merge: pages with different names stay apart, so "Sam" and "Sam Lee" are two pages even if they are one person. Agents with the same name and a different setup stay apart. There is no way to undo a merge.

Syncing again after the merge adds nothing: every device picks the same survivor, so the counts of chats, inbox items, pages and agents stay as they are.

After the first sync with a new device, each device shows a summary once. On a Mac, the device's row in **Settings → Devices** has two lines: what came from that device ("From iPhone 16 Pro: 8 inbox items, 3 chats") and what was merged ("Merged: the pet, 2 memory pages, 1 agent"). The lines go away when you close the page. On a phone, a sheet "Paired with <Mac>" lists the same, and **Done** or a swipe closes it for good. A line with nothing in it is left out.

### Chats on several devices

Every chat on any device syncs to every other device, through the devices in between. Each chat belongs to the device that runs it, and only that device's agent answers in it. On the Mac, see [Chats from your other devices](/docs/chat/#chats-from-your-other-devices).

On a phone that runs on its own, **Chats** in the chat menu starts with **New chat**, then lists the phone's chats and those of your Macs, newest first. The phone keeps every synced chat; its limit of 50 counts only the chats it runs itself. Under the chat that is open on each device right now, the caption shows that device's icon and name. A device that is not paired with this phone, such as a Mac paired only with your other Mac, is labelled with the name it gave itself. Only the phone's own chats can be deleted, by swiping; a delete reaches every device.

- **A chat of a reachable Mac.** When the Mac that runs the chat is paired with this phone and synced in the last 2 minutes, the chat opens as a chat with that Mac. Your message goes to the Mac, which opens the chat and has its agent answer there, and the reply streams to the phone. Both show the message as sent from this iPhone. If the Mac is in the middle of a turn, the message waits on the phone and goes as soon as the turn ends, also after you leave the chat. The chat menu names the Mac.
- **Read-only chats.** Any other chat opens read-only, with a note and **New chat**, which starts a chat on the phone:
  - "<Mac> is unreachable since <time>. This chat is read-only." The Mac has not synced with the phone for over 2 minutes.
  - "<device> is not paired with this iPhone. This chat is read-only." Messages are never relayed through another Mac.
  - "This chat runs on <iPhone>. Continue it there." The chat of another phone.
  - "<Mac> has not synced with this iPhone yet. This chat is read-only." The Mac is paired with the phone but the two have not synced yet.
- **On a Mac.** The phone's own chats show on every Mac read-only, labelled with the phone's name, as a Mac cannot send into a phone.
- **What the phone shows of a Mac's chat.** The messages and the final text of each reply. Tool steps, forms and notices are one line each. A screenshot loads from its Mac while that Mac is reachable; otherwise the line says "The image is on <Mac>."

A Mac keeps the token of each Mac it paired to, and the token each Mac that paired to it gave it, in the Keychain (`ironpet.sync-peer`). After an update, macOS may ask again before ironpet reads them. ironpet then starts without the prompt, and the Devices page shows **Keychain access needed** with **Allow Keychain access**. Until you press it, the Mac does not sync with the Macs it paired to, and can't chat in the sessions of a Mac that paired to it. Press it and answer the macOS prompt to start again. A Mac that paired to this one also offers a new token at its next sync when this Mac can't read the old one. If macOS lets ironpet replace the old item without asking, chatting in that Mac's sessions works again before you press the button; otherwise it works once you press it.

## Job host

With more than one Mac paired, only one of them runs the inbox scan, the inbox review, the memory digest, the journal and writing style learning, so two Macs do not repeat them. That Mac is the job host. Until you choose one, it is the Mac with the lowest node id. To choose, open **Settings → Devices**, find **Background jobs** and pick a Mac under **Job host**. The picker appears once this Mac knows another Mac. The choice reaches the other Macs with their next sync, and the last choice made on any Mac wins. If the job host is off, nothing runs the jobs until it is back or you pick another Mac. A phone is never a job host and runs none of these jobs. Each automation has its own host, which you set in the automation's Edit sheet (see [Where an automation runs](/docs/automations/#where-an-automation-runs)). The job host also makes the transcript and summary of a meeting recorded on a Mac that is not the host, and of a phone meeting set to be processed on the Mac (see [Meetings on several devices](/docs/meetings/#meetings-on-several-devices)). The job host's inbox scan and memory digest also read the chats of your other devices, such as your iPhone, and the job host starts each device's chats at their current end, so it does not read what was written before it became the host. A newly paired device's older history is skipped, not read later: a scan reads the 50 newest chats and at most 12,000 characters of each. An inbox automation runs for an item synced from another device only if the item was created after the automation began running on this Mac, and never for an item another automation filed.

## Tools across devices

An agent on one device can use the tools of the devices paired with it. The tool names start with the device's name in lowercase, for example `studio__files_read` for a Mac called Studio or `ada_s_iphone__calendar_events` for a phone. The description of each starts with "Runs on <device>." Two devices with the same name get a number.

- **The phone's agent uses a Mac.** When a request starts, the phone asks each paired Mac for its tools and gives the ones that answered to the model. The Mac's tools include the file tool, which reads a text file only inside the folders the Mac's chat works in, and the memory, inbox, automation and Desktop control tools. Turn on **Phone agent** in **More → Settings** to use this.
- **The Mac's agent uses other devices.** The Mac's agent sees the tools of each paired Mac and of each phone with its app open. This works in chats you start, and not in background jobs.
- **The device that runs a tool decides.** A Mac applies its own rules to a call from another device as it does to its own agent: a file outside its folders is refused, Desktop control off refuses desktop tools, and the refusal comes back in the Mac's words. The Mac's auto-approve settings do not apply to calls from other devices. A phone runs a call under its own iOS permissions, and actions that send, post, delete or pay still ask on the phone.
- **Approval names the device.** A call that needs approval shows a card on the phone, or a bubble on the Mac, with "Runs on" and the name of the device that will run it. The tool runs only after you tap **Allow**. **Deny**, no answer in 2 minutes, or a device that goes off runs nothing.
- **A device that is off.** A Mac that does not answer within 4 seconds has no tools in that request, and the agent tells you it is not reachable. A phone has tools only while its app is open, because iOS closes the connection when the app goes to the background. A call to a device that dropped fails at once. Nothing is queued, so it never runs later when the device comes back. Ask again once it is on.
- **Which device ran it.** A tool step that ran on another device says "Ran on <device name>" in the chat. See [Chats from your other devices](/docs/chat/#chats-from-your-other-devices).

A paired device is trusted like you at the keyboard for these tools, so revoke a device you no longer trust. [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md) lists what each direction can do.

## Network and security

| Setting | Key | Notes |
| --- | --- | --- |
| Remote API | `remote.enabled` | Default off |
| Port | `remote.port` | Default 47380. Ports 47321 to 47340 can't be used |
| Address | `remote.address` | Empty uses the first line of the Network list in **Settings → Devices**, with Tailscale first. Otherwise an address from that list, an IPv4 address of this Mac, or the URL of your own HTTPS front, such as `https://mac.tailnet.ts.net` |
| Machine name | `remote.machineName` | Empty uses the name from System Settings |

The remote API listens only on the address you pick. Any device on that network can reach the port, though only a paired device with a valid token gets past it. On a public Wi-Fi, keep the remote API off.

The connection uses a self-signed certificate, and the QR code carries its fingerprint, so the phone accepts only your Mac. The Mac keeps its remote API identity key, and files a paired phone uploaded, in `~/.ironpet/remote/`.

Routes, details and risks are in [SPEC.md › Remote API](https://github.com/irtazahashmi/ironpet/blob/main/SPEC.md#remote-api), [SPEC.md › iOS app](https://github.com/irtazahashmi/ironpet/blob/main/SPEC.md#ios-app) and [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md), which lists everything a paired phone can read and change.
