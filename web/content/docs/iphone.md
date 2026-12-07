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

Revoke any device from the same Settings page. To pair more Macs or phones, see [Several devices](#several-devices).

## Try the demo

No Mac at hand? **Try the demo** at the bottom of the pairing screen opens every tab with sample data: a pet that needs you, a chat with a command waiting for Allow, an Inbox, agents, alerts, automations, meetings, memory and screen text. Buttons work: Done clears an Inbox item, Allow runs the sample command, and a message you send gets a short canned reply. A **Demo** strip stays at the top of every tab.

The demo runs entirely on the phone. It sends nothing over the network, asks for no Face ID, and leaves no pairing, chat history or files behind. Tap **Exit demo** in the strip, in More → Settings or in the Device sheet to go back to pairing. Closing the app also ends it.

## What the phone shows

The phone has five tabs: Pet (with Today), Chat, Inbox, Agents and More. More holds Alerts, Automations, Meetings, Screen and Settings, plus your [dashboards](/docs/dashboards/#on-the-iphone) and [Memory](/docs/memory/#the-memory-section).

- **Chat.** Messages land in the chat that's open on the Mac and are marked "iPhone". The Mac doesn't read them aloud. **Chats** in the chat menu lists the Mac's saved chats, including those synced to it from your other devices. The chat open on each device carries that device's icon and name. A chat that runs on another device opens read-only, with "This chat runs on <device>. Continue it there." and no **Open on Mac**. Remote mode stores none of it on the phone. When background subagents, shells, monitors, workflows or jobs are active, a pill above the input opens the **Background work** sheet where you can inspect output, stop shells, workflows or jobs, and clear finished rows.
- **Attachments.** The attach button in the chat input offers Photo, File and Take Photo. Take Photo opens the camera and attaches the picture you confirm like a library photo. It does not appear on a device with no camera. If camera access is off, tapping it shows how to turn it on in Settings, with a button that opens the app's Settings page.
- **Approvals.** The phone can answer Allow / Deny and chat forms, so treat a paired, unlocked phone like your Mac.
- **Voice.** With [voice notes](/docs/voice/#voice-notes) on the Mac, the phone can stream dictation into the chat, and in voice mode it plays [spoken replies](/docs/voice/#spoken-replies) on the phone.
- **Voice mode.** The chat input has two voice buttons. The microphone to the right of the field dictates. The waveform inside the field starts voice mode when the field is empty, and turns into Send once you type or attach something. The microphone is off while voice mode runs. The phone listens, decides on the phone when you stopped talking, and sends the message to the primary chat with no second tap. A pause of 2.5 seconds after you speak ends the message. Voice mode stays on until you tap the waveform button again (it shows a stop square): 20 seconds of silence only ends that turn and listening starts again, and so does a sent message once its reply is read. In voice mode the phone reads the whole reply, sentence by sentence as it is written, and the agent is told to keep it very brief. A message you type or dictate is not read, and the speaker button below a reply reads it in full on request. Turning voice mode off, tapping the microphone or typing stops a reply that is playing. Tapping the button sends nothing partial. These are the same defaults as the Mac's [spoken messages](/docs/voice/); the phone does not read your Mac's `voiceMode` settings yet.
- **Action button, Control Center and lock screen.** On iOS 18 and later, Shortcuts and lock screen / Control Center controls offer two actions without unlocking or opening the app (both need the app to be paired with your Mac; iOS 17 has no shortcut or control):
  - **Start voice mode** starts listening, and listening and the spoken reply continue while the screen is locked or another app is open. A Live Activity on the lock screen and in the Dynamic Island shows that IronPet is listening, with a Stop button. When listening cannot start, a notification says why: not paired, Mac not reachable, or microphone not allowed.
  - **Start IronPet recording** starts a room meeting recording (Action button, Control Center or lock screen). A second press or **Stop** in the Live Activity ends it and sends the audio to the Mac. See [Record the room with the iPhone](/docs/meetings/#record-the-room-with-the-iphone).
- **Memory.** Browse and search every page from the Mac, and pin or forget facts. Inline editing, adding facts, renaming and merging pages are done on the Mac.
- **Inbox.** The Inbox tab shows the same list as the Mac. **Done** and **Remove** work on either, and **+** adds a task and **Edit** changes one: title, description, due date and labels. Chips above the list filter by one label (see [Inbox](/docs/inbox/#on-the-iphone)). When the Mac runs an older version that doesn't serve the Inbox, the tab is empty instead of showing an error.
- **Automations.** Automations created or changed from the phone always wait for **Approve** on the Mac, even with auto-approve on.
- **Meetings.** The phone can read summaries and transcripts, after Face ID or your passcode. **Record** in the top left records the room through the phone's microphone and sends the audio to the Mac, which turns it into a [meeting](/docs/meetings/#record-the-room-with-the-iphone). It can also stop a recording that runs on the Mac, and never receives audio. **Upload** in the top left sends an m4a, mp3 or wav file to the Mac, which imports it as a [meeting](/docs/meetings/#import-an-audio-file). You can also pick **IronPet** in the share sheet of Voice Memos, Files or another app. The file waits on the phone until the Mac is reachable, continues where it stopped when the connection drops, and the phone deletes its copy only after the Mac has the whole file. Sending happens while the app is open. The limits are the Mac's: 4 hours and 1 GB.
- **Screen text.** Reading screen captures on the phone needs an extra per-device switch on the Mac (**Settings → Devices → Screen text**).
- **Records.** Tapping a record id in chat, such as `meeting_9f3c1e`, opens that record's details.

Meetings and screen capture can only be turned off from the phone, never on.

## Phone agent

**More → Phone agent** opens an agent that runs on the phone itself, so it works when the Mac is asleep. It calls Claude (the default, `claude-sonnet-5-5`) or OpenAI directly, with an API key you enter in its settings. The key stays in the phone's Keychain.

It can add and read Inbox items, read memory, read your calendar, add reminders, fetch public web pages and tell the date. An item it adds while the Mac is out of reach waits on the phone and goes to the Mac's Inbox when the Mac answers. Coding, repositories and the Mac's screen need the agent on the Mac, and the phone agent says so. What you type to the phone agent goes to the provider you picked.

Once a key is set, the phone agent appears in the Mac's agent list (`agents_list`) as an agent of that device, with no pet and no chat on the Mac. Details are in [SPEC.md](https://github.com/irtazahashmi/ironpet/blob/main/SPEC.md#phone-agent).

## Running on the phone alone

On a fresh install the app asks **Connect to a computer** or **Run on this phone**. A phone that already paired with a Mac stays a remote.

**Run on this phone** needs no Mac. The setup walks through Welcome, Agent, Apps, Voice, About you, Pet and Ready, and ends in a chat with your pet.

The Voice step lists the speech models with their sizes and downloads the ones you tap, with a progress bar. With the models downloaded, dictation, voice mode and meetings run on the phone: the microphone button types what you say, voice mode sends it to the agent and reads the reply aloud, and **Meetings** (in the chat menu) records a room, then shows a transcript with speaker labels and a summary from your summary model. Tap a speaker to name them, and later meetings label that voice. Settings → Voice sets the speech model, spoken replies and the dictation language (Serbian is written in Latin script). Conversations are saved and listed under **Chats** in the chat menu, with the chats of your other devices (see [Chats on several devices](#chats-on-several-devices)), and switching to a computer and back keeps them, your meetings, memory, inbox and app connections.

The chats, meetings, inbox and memory are in one database in the app's storage, left out of backups. It also keeps a log of every change to them, with an id for this phone, for sync between your devices; the log never holds recordings or voices. Memory is kept the way the Mac keeps it: pages of short facts, one per line the agent writes, so a page made on either device is the same page on both. An automation synced from your Mac runs only on the Mac. A phone updated from an earlier version moves its data into the database at the first launch.

If the phone was paired with your Mac before you switched it to run on its own, it syncs with that Mac whenever it can reach it: when you open the app, every minute while it is open, and a couple of seconds after you or the phone's agent change something. It can sync with more than one Mac; see [Several devices](#several-devices). An inbox item added on the phone shows in the Mac's Inbox, memory written on either device shows on both, and the Mac's automations and dashboards come to the phone. When both devices changed the same item while apart, a change to a different field is kept from each, and for the same field the later change wins. A delete wins over changes made before it, on both devices. Chats sync too, as [Chats on several devices](#chats-on-several-devices) describes. Meetings stay on the device that has them for now. A phone that never paired with a Mac keeps everything to itself, and a phone used as a remote keeps nothing.

- **Agent.** Add an API key for Anthropic, OpenAI or any server that speaks the Chat Completions format at a base URL you type, and pick a model. Meeting summaries can use a different provider and model from the chat. Keys stay in the phone's Keychain and go only to their provider.
- **Apps.** Sign in to Composio, or paste a Composio API key, then connect Gmail, Calendar, Slack and more. Ask "what did Anna email me today?" and the agent reads your mail. Sending, posting, deleting or paying asks first.
- **About you and Pet.** Your answers become memory pages on the phone. Pick one of the built-in pets and give it a name.
- **Settings.** Open the chat menu, then **Settings**, to change providers, models and app connections, or to switch to a computer. A remote phone switches the other way in **More → Settings → Mode**. Your memory, inbox and connections stay on the phone when you switch. The conversation itself is not saved when you close the app.

Coding agents, repositories, the Mac's screen and desktop apps need a computer. Voice without a Mac, and meeting recording with a transcript, speaker labels and a summary on the phone, are not available yet.

## Several devices

You can pair any number of Macs and phones. Each device keeps its own copy of the inbox, tasks, notifications, memory, agents, automations, dashboards and chats, and syncs it with the devices it is paired with. Meetings stay on the device that has them for now.

- **Mac with Mac.** On the first Mac, open **Settings → Devices**, turn on the remote API and press **Copy pairing link**. On the second Mac, open **Settings → Devices**, press **Pair…** next to **Pair with another Mac**, paste the link and press **Pair**. Press **Allow** when the first Mac's pet asks. The second Mac then syncs with the first right away, every minute, and a couple of seconds after it changes something. The first Mac does not run the sync back, and it cannot also pair to the second one. With the pairing, the second Mac gives the first a token for itself, so each Mac can send messages into the other's chat sessions. **Remove** or **Revoke** on either Mac ends both tokens.
- **Phone with several Macs.** A phone that runs on its own pairs with each Mac from its Settings: open the chat menu, then **Settings**, and under **Paired devices** tap **Pair a new device**, then scan or paste that Mac's code. It syncs with every Mac in the list. A phone used as a remote also keeps several Macs, but shows one at a time: open the Device sheet with the gear button on the Pet tab and tap a Mac under **Paired devices** to use it. It keeps no data and syncs nothing.
- **Changes travel through the devices in between.** A device syncs only with the devices it paired with. A change still reaches the others: when your phone is paired with Mac A, and Mac A with Mac B, an inbox item added on the phone reaches A at the phone's next sync and B at A's next sync with B, marked as made on the phone. A Mac that only answers the other one gets that Mac's changes at its next sync, within a minute.
- **A new device gets the whole history.** The first sync of a newly paired device brings everything the other device has, including what that device got from others, in pages.

An iPhone shows under its model name, such as "iPhone 16 Pro", because iOS gives apps only "iPhone" as the device name. A phone that runs on its own can rename itself in Settings, under **This device**, with **Name**. The Mac's Devices page and the session labels show the new name after the next sync. Clearing the field brings the model name back. A phone used as a remote sends its model name when it pairs and has no rename field.

Each device lists itself and the devices it paired with, not the whole set. On a Mac, **Devices paired with <name>** in **Settings → Devices** lists the phones and Macs that paired to it, then the Macs it paired to (**Paired from this Mac**). On a phone that runs on its own, the list is under **Paired devices** in Settings. Each device shows **Reachable** when its last sync with that one worked in the last 2 minutes, and **Unreachable since** the time of that sync otherwise, for example "Unreachable since today 09:12". A device that never synced shows **Not reached yet** on the Mac and **Not synced yet** on the phone.

To stop syncing with a device, remove it:

- On a Mac, **Revoke** a device that paired to it, or **Remove** a Mac it paired to.
- On the phone, swipe a Mac in the list and tap **Remove**.

The two devices no longer sync, and data they already synced stays on both. The other device forgets this one the next time the two can reach each other: a Mac you removed from another Mac or from a phone is told at once when it answers. A Mac that cannot be reached is told later: the Mac or phone you removed it on asks again at launch and every minute until it answers. A device that a Mac revoked learns it at its next request to that Mac and drops the Mac from its own list.

A phone paired with one Mac before this version keeps that Mac in both modes, with no new pairing.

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
