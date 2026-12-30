---
title: Meetings
description: Record and transcribe meetings, get a summary with action items, and recognise who spoke.
section: Features
order: 13
---

Meeting transcripts record your microphone and one app's audio, transcribe them, and write a summary with decisions and action items. They're off by default. They reuse the voice setup from **Settings → Voice**: the models on this Mac, or the transcription server (`voice.baseUrl`, `voice.model` and the key in the Keychain); see [Voice notes](/docs/voice/#voice-notes). On this Mac, **Settings → Meetings** shows the same **Speech to text model** picker as Voice, because dictation, voice notes, voice mode and meetings share one model. Speaker labels have a status line with a **Manage models** link. Downloads and Delete are on **Settings → Models**.

**Systems.** Recording works on macOS, Windows and Linux. The server on a Mac records the microphone and one app's audio, reads who is speaking in Zoom, Meet and Teams through Accessibility, recognises speakers with an on-device model, and offers to record when an app holds the microphone. A Windows or Linux server does not record itself. The desktop app on Windows or Linux records the microphone and one app's audio on its own computer and sends them to the server, whether the server runs on the same computer or on another one, as described in "Recording on Windows and Linux" below. A Mac with the desktop app can also record for a Windows or Linux server, and for a Mac server on another computer, as described in "A server on another computer". A Windows or Linux server transcribes, summarises and recognises speakers with the models on its own computer (see [Voice](/docs/voice/#on-a-windows-or-linux-server)) or with a voice server, and takes an imported audio file the same way.

Turn them on under **Settings → Meetings**. On a Mac the switch turns on only after the voice server passes the same test as **Test connection**. A Windows or Linux server with its speech models downloaded needs no voice server.

With the feature off there is no menu item, no shortcut and no panel, and macOS is never asked for microphone or screen access.

Recording people without their consent is illegal in many places. The first meeting shows a notice about consent, and the recording status always shows beside your pet.

## Recording a meeting

Choose **Start meeting transcript…** from your pet's menu, or press the meeting shortcut if you set one. A small panel asks which app to record. A running Zoom, Teams, Webex, Slack or FaceTime is preselected, then your last choice, then a running browser. **All system audio** is always offered, and ironpet's own sound is always left out. The first time, macOS asks for Microphone and Screen & System Audio Recording access.

While recording, a compact bubble next to your pet shows a red dot, the app name, a level meter for Me (your microphone) and Them (the app) with the elapsed time, and the newest timeline entry. The chevron expands the bubble into one timeline of the speakers' turns and your notes in time order. Lines from one speaker join into a paragraph, and a grey "transcribing…" line ends the timeline while chunks wait.

The × in the bubble's header asks **End this recording?** with three buttons. **Save** stops and keeps the recording, **Continue Recording** closes the alert, and **Discard** stops and deletes the meeting folder with everything transcribed so far. The bubble has no hide button while recording. After you stop, the hide × shows on hover again, and a hidden bubble leaves a red **Recording** or progress button on your pet that shows it again.

The bubble also has a field for your notes; see [Notes](#notes).

### Recording a meeting in the room

To record people talking in the same room, choose **Record meeting in the room** from your pet's menu. It opens the same panel with **Room (microphone only)** preselected, and it stays the preselected choice next time. Room records only your microphone, like a voice recorder, so macOS is never asked for Screen & System Audio Recording and nothing is captured from the Mac. The consent notice still applies: tell everyone in the room.

A room meeting has one level row, **Room**, instead of Me and Them. Its chunks are `room-001.wav` and so on. With **Recognise speakers in meetings** on and the models downloaded, ironpet splits each chunk into speakers and names them like the Them track (`Speaker 1: …`, or a stored voice name). Without that, every line reads `Room: …`. A meeting never downloads the models. The transcript header names the app `Room`, and **Regenerate** splits the room track into speakers too.

Room recording only starts when you start it.

With **Offer to record calls** on (the default), when another app holds the microphone for about 10 seconds, your pet asks whether to record it. Nothing records until you click **Record**.

## Recording on Windows and Linux

The desktop app records the microphone and the audio of one app, and offers to record when a call starts. This section lists what each system needs. The recording is sent to the server and processed there, as on the Mac.

**When the app offers to record.** Windows reports which app holds the microphone through the privacy settings of the system (`CapabilityAccessManager`). Linux reads `pw-dump` every 3 seconds, only while meetings are on, and looks for an app from its list (Zoom, Teams, Webex, Slack, WhatsApp, Chrome, Edge, Firefox, Chromium, Brave) that has a stream recording from the microphone. After the call has held the microphone for 10 seconds, a card beside the pet says "Looks like a call in Zoom. Record it?" with Record and Not now. The card disappears after 60 seconds, and Not now silences that app until its call ends. When the pet is hidden, the offer is a system notification. Recording never starts without a press on Record.

**The other side of the call.**
- Windows records one app's audio through process loopback, with the app and the programs it starts. That needs Windows 10 build 20348 or later, or Windows 11. On an older build the card says so in one line and offers All system audio or Microphone only. It starts neither until you choose.
- Linux records one app's playback with `pw-record --target <serial>`, which needs PipeWire 0.3.44 or later. Without PipeWire, or when the app plays no sound yet, the card says so in one line. It offers All system audio when PipeWire or a PulseAudio server is there (read through `pw-record` or `parec`), and Microphone only in every case.

**Names from the call window.** The app reads the window of Teams and of Meet in Chrome, Edge or Brave once a second, and keeps only the display names and who is marked as speaking. It never keeps chat text. Zoom's window is not read on Windows or Linux, so Zoom speakers get names from their voice only, through the voiceprints under Recognising speakers.
- Windows uses UI Automation.
- Linux uses AT-SPI and needs a running accessibility bus. Chromium and Chrome publish the page only when started with accessibility on, for example `--force-renderer-accessibility`. Without it, the names come from voices.

**Where it goes.** With a server on the same computer, the switch Meeting transcripts in Settings, Meetings turns recording on, and the Start buttons are there while it is on. With a server on another computer, the switch "Record meetings on this computer" turns it on as well. Both send the audio through the same two routes the Mac uses for a server on another computer, so the first-time notice, the 30 second chunks, the wait while the server is away and the restart behaviour are the ones described under "A server on another computer".

**Which app.** Start meeting transcript records the first running meeting app of Zoom, Microsoft Teams, Webex, Slack and WhatsApp, then the app you recorded last if it still runs, then a running browser, and all system audio when none runs. A press on Record in the offer records that app. Record meeting in the room records the microphone alone.

**When one app's audio cannot be recorded.** Nothing starts and nothing is sent. A card says why in one line ("This version of Windows cannot record Zoom on its own. It needs Windows 11 or Windows 10 build 20348.", "Recording Zoom on its own needs PipeWire, and this computer does not run it.", or "Zoom is not playing any sound, so there is nothing to record from it.") and offers All system audio and Microphone only. The recording starts when you press one of them.

**Speaker names.** The names the call window showed (see "Names from the call window" above) go to the server with the recording as a list of times and names, `speaker_timeline`, and nothing else from the window. The server names a voice after the participant shown while it spoke, as the Mac does, and keeps the list as `call-timeline.json` in the meeting folder so a rebuild names the voices again.

## The notice before the first recording

The desktop app shows a notice the first time you start a recording, titled "Tell the people on the call". It says that ironpet records your microphone and the audio of the app you pick, sends it to the transcription server from **Settings → Voice**, and writes the transcript to `~/.ironpet/meetings` on the server's computer. It also says that recording other people without their consent is illegal in many places, and asks you to tell everyone first. Choose **I will tell them** to start. The server records with no prompt of its own, so the notice comes from the app. The recording panel stays on screen for as long as ironpet records.

In the desktop app, **Start meeting transcript** and **Record meeting in the room** are on the Meetings page. They appear only when the server can record, transcripts are on and nothing is recording. **Stop recording** ends it, and **Who is this?** in **Settings → Meetings** asks about voices the server could not name.

## A server on another computer

When the desktop app on a Mac is paired with a server on another computer, it records the meeting itself. The microphone and the audio of the app you choose are recorded on the computer in front of you, in two tracks, Me and Them, and sent to the server, which transcribes them and saves the meeting as it does for its own recordings. The server's own recorder is not used.

The switch **Record meetings on this computer** is in **Settings → Meetings**, in the group **On this computer**. It is off by default, and it is off again after you pair with another server. While it is off, the Start buttons say "Recording on this computer is off.", with a button that shows the switch. Nothing is recorded and nothing is sent. With a server on the same computer the group is not shown and the server records as before.

Start meeting transcript picks the first of Zoom, Microsoft Teams, Webex, Slack, FaceTime, WhatsApp, Chrome, Safari, Arc, Firefox and Edge that has an audio process, and records all system audio when none does. Record meeting in the room records the microphone alone. The first time macOS asks for the microphone and for system audio recording, which needs macOS 14.2 or later. On an older macOS the app cannot record one app's audio and says so, and the room recording, which needs no tap, still works. The microphone and the app's audio are open only while a recording runs.

The recording panel says "Recording on this computer, sent to <server name>". Stop recording ends the recording on this computer only. Desktop mode turns off when a recording starts, as it does for the server's own recording.

The app cuts each track into 30 second chunks and keeps them in its own folder until the server has answered 200 for each. If the connection drops, recording goes on and the chunks go out when the server is back, one after the other, with a longer wait after each failure up to one minute. If the app quits or restarts with chunks left, it sends them the next time it starts. The app deletes the last copy after the server accepted the finished recording. A recording is sent only to the server it was made for, never to another one you pair with later. Settings, Meetings says how many recordings wait to be sent.

A server that is too old to take the two tracks makes Start say "The server on <server name> is too old to take recordings from this computer. Update it." Nothing is recorded then. A Mac server records on its own computer for a Mac desktop app, and automatic call detection and the question "Record this call?" run on a Mac server's computer, and the speaker names from the Zoom, Teams or Meet window are read there. On Windows and Linux the desktop app asks and reads the window on its own computer.

## Files

Each meeting gets a folder in `~/.ironpet/meetings/<YYYY-MM-DD-HHmm>/` with:

- 16 kHz mono WAV chunks, `mic-001.wav` and `them-001.wav`, or `room-001.wav` for a room meeting, while the meeting is recorded and transcribed
- `audio.m4a`, the compressed recording that replaces the WAV chunks once the transcript is done (see [Compressed recording](#compressed-recording))
- `transcript.md`
- `summary.md`
- `notes.md`, if you typed [notes](#notes)

A chunk closes at the first silence after about 2 minutes, and is cut at 5 minutes. Each chunk is sent to the transcription server as soon as it closes, and `transcript.md` is rewritten after every chunk:

```text
# Meeting 2026-11-14 14:00 (Zoom)
[14:02:10] Me: Can we ship the fix today?
[14:02:15] Them: Yes, after the review.
```

When the call plays on the Mac's speakers, the microphone also picks up the other side. ironpet drops a Me line from `transcript.md` when at least 60% of its words also appear, spelled the same or nearly the same, in the Them lines that started from 3 seconds after it to 6 seconds before it. That catches an echo the transcriber heard with small spelling differences, split into two lines, merged into one, or cut short. Only Me lines of 4 or more words are checked, so a short repeat such as "8 o'clock?" stays under Me, and a real echo of a short line stays too. Lines where you talk over the echo keep most of their own words and stay. A line that is mostly echo with a few words of yours is dropped. Headphones and calls with their own echo cancellation produce no echo, so nothing is dropped. **Regenerate** applies the same rule to old meetings.

ironpet asks the server for `response_format=verbose_json` to get timed segments (Whisper `segments`, Parakeet `sentences`). If the server rejects that with a 400, as OpenAI's `gpt-4o-*-transcribe` models do, ironpet retries once with `json`. If the server answers with only text, which is what mlx-audio does for Parakeet, each chunk becomes one line stamped with the chunk's start time.

The recordings are yours, so ironpet never deletes them. Remove a folder when you no longer need it.

### Server trouble

A chunk that fails to transcribe stays on disk and is retried with a growing delay while recording continues. The timeline ends with "transcribing…" while chunks wait, and the transcribing bubble shows how many. A chunk that still fails when you stop gets a line like `[14:02:00–14:04:05] (not transcribed: <reason>)`. **Retry** in the panel tries it again.

One try of a chunk ends after 10 minutes without an answer. The chunk then counts as failed with the reason "transcription did not finish within 10 minutes", so a server that never answers cannot keep the meeting in the transcribing state.

If ironpet quits or crashes during a recording or before its transcript and summary are done, the folder keeps a hidden `.unfinished` file. At the next launch the Mac that makes meeting text transcribes the saved chunks again when the transcript is incomplete, or only writes the summary when the transcript is complete, and then removes the file. A meeting that already has a summary is not changed. If the rebuild fails, the file is removed anyway and the reason shows in the meeting's Regenerate error.

## Notes

Type what mattered to you while a meeting records: in the recording bubble on the Mac, or on the Meetings screen while the iPhone records. On the iPhone the text is saved as you type, so it is still there if the app quits before you stop. On the Mac the bubble has a one-line field, and a note you have not sent is not saved. Return or the arrow button adds the note with the time of day as a `[HH:mm:ss] text` line in `notes.md` in the meeting's folder, and the note appears in the timeline as "Note m:ss". The arrow stays grey while the field is empty. The field takes the keyboard only when you click it.

The summary is built around your notes. It covers each of them, keeps their order and wording where it can, and takes the details from the transcript. A long transcript is shortened for the summary agent, your notes never are. A meeting without notes is summarised as it always was.

You can edit the notes afterwards, on the meeting's page on the Mac or the iPhone. That does not change the summary by itself: press [**Regenerate**](#regenerate) on the Mac. Notes are plain text, and they sync between your paired devices like the title. If two devices edit them, the later edit wins.

## Summary

When the transcript is final, ironpet runs the summary agent and model from Settings and writes its answer to `summary.md`: a short summary, decisions, and open action items as a checklist. A "Meeting summary ready" bubble opens it. **Open in chat** starts a new chat with `transcript.md` and `summary.md` attached. Open transcript and Open summary open a copy of the saved text, and changes you make in that copy are not saved.

The summary agent only gets the meeting folder and can't change anything: ironpet refuses every permission request from it, and writes `summary.md` itself.

The [Inbox scan](/docs/inbox/#meetings) adds the action items marked `owner: Me` to the Inbox, and one bubble says how many. It sends those items to the summary agent to write the Inbox titles. Items owned by someone else stay in the summary.

## Past meetings

The Transcripts section of the ironpet window lists past meetings with their summary and transcript, **Ask** (with your pet's name), **Regenerate** and **Move to Trash**.

### Suggested title and speaker names

After the summary of a room recording or an imported file, the summary agent also proposes a title and a name for each voice that someone addresses or introduces by name in the transcript. A voice nobody names gets no suggestion, and a call meeting is not asked for either. Open the meeting in the Transcripts section. A **Suggestions** card shows the title and each name in a text field. Change the text if the agent got it wrong, then press **Use**. **Dismiss** drops them all.

- An accepted title is saved as `title.txt` in the meeting folder and replaces the date as the row heading on the Mac. The date moves to a line under it. The iPhone Meetings list shows the title too, with the date underneath.
- An accepted name replaces `Speaker 2` in every line of `transcript.md` and in `summary.md`, and stores the voice in the voice store when **Recognise speakers in meetings** is on and the voice has enough speech. This is the same step as naming a speaker right after a meeting. Labeling a speaker also ensures a `person` page for them in Memory (linked to the meeting) and re-queues the updated summary for reflection when **Learn from meetings** is on. The voice data stays in memory, so after you quit ironpet the lines are still renamed but the voice is not stored.
- Suggestions wait in `suggestions.json` in the meeting folder until you accept or dismiss them. **Regenerate** replaces them and keeps a title you accepted.
- The instruction that asks for them is the prompt `meeting-suggestions` in Settings → Prompts.

### Import an audio file

**Import**, at the top of the Transcripts section, turns an m4a, mp3 or wav file into a meeting, for example a recording from your phone or a voice recorder. Pick the file in the dialog, drop it on the list, or open it with ironpet from Finder (**Open With**). Because you start it yourself, Import works even when meeting transcripts are turned off. The meeting gets a transcript, speakers and a summary from the same steps as a room recording: ironpet cuts the audio into `room-NNN.wav` chunks in the meeting folder, transcribes them with the server and model from Settings → Voice, names the voices when **Recognise speakers in meetings** is on and the models are downloaded, and runs the summary agent. The transcript header names the app `Imported audio`.

- The meeting's date is the file's creation date, or the time of the import when the file has none.
- A file over 4 hours or 1 GB, or in another format, is refused with a message that names the limit. No meeting is created.
- With a transcription server chosen, the audio goes to it. With **This Mac**, it stays on the Mac. Either way, tell the people on the recording. Video files are not imported.
- When the audio was saved but the transcript or summary failed, the meeting stays in the list. **Regenerate** tries again.
- One import or regeneration runs at a time. Several dropped files are imported one after another.
- From the iPhone, **Upload** in the Meetings screen or the share sheet sends a file to this Mac, which imports it the same way and refuses it with the same messages. See [the iPhone page](/docs/iphone/#what-the-phone-shows).

### Record the room with the iPhone

**Record** in the iPhone's Meetings screen records the room through the phone's microphone. Recording goes on with the screen locked or the app in the background, and a Live Activity shows a running timer, a level meter and a **Stop** button. After you stop, it stays up and says where the recording is: "Recording queued", "Transcribing on your iPhone" and then "Meeting saved" on a phone that runs on its own, or "Sent to your Mac" once the Mac holds the whole recording. The Mac does not tell the phone when it transcribes, so the activity does not say that. If the microphone is interrupted it says "Recording interrupted". The phone writes the audio in 30 second chunks and sends each one to the Mac while you record. A chunk stays on the phone until the Mac confirms it, so a Mac that is asleep or off the network loses nothing: the phone keeps recording and sends everything once the Mac is back. After you stop, the Mac builds the meeting from the chunks with the same steps as an imported file, and keeps the audio in the meeting folder. The limit is 4 hours. The consent notice applies as for any room recording.

On iOS 18 and later, **Start IronPet recording** starts the same recording without opening the app. Put it on the Action button (Settings → Action Button → Shortcut), or add the **Start IronPet recording** control in Control Center or on the lock screen. One press starts the recording, and a second press or **Stop** in the Live Activity ends it. The control's switch is on while a recording runs. It works with or without a paired Mac. A phone that runs on its own saves and processes the meeting on the phone. A phone paired with a Mac that is offline or asleep keeps the audio and sends it once the Mac is back. When the recording cannot start, the error says why, for example that the microphone is not allowed. iOS 17 has no shortcut or control.

### Regenerate

**Regenerate**, the circular arrow next to **Ask**, rebuilds a past meeting from its saved audio (the WAV chunks, or the compressed `audio.m4a` that replaces them), for example after you named a voice or changed the transcription model. It has two choices:

- **Transcript and summary**, the default click, transcribes every `mic-NNN.wav` and `them-NNN.wav` chunk (or `room-NNN.wav` chunk for a room or imported meeting) again, decoding them from `audio.m4a` first when the clean-up already deleted them, with the server and model from Settings → Voice, names the voices from the voice store when speaker recognition is on, and runs the summary agent and model from Settings → Meetings.
- **Summary only** skips the audio and summarises the current `transcript.md` again, which is what you want after naming a speaker or editing the notes.

Both choices read `notes.md` as it is now and leave it unchanged. Nothing in the folder changes until the whole run has succeeded. The files it replaces stay as `transcript.prev.md` and `summary.prev.md`. Only one generation is kept, so a second regeneration overwrites them. A failure leaves the old files and shows the error under the toolbar.

While it runs, the row and the page header show "Transcribing chunk 2 of 5", then "Summarising". One meeting is rebuilt at a time. The button is disabled, with the reason in its tooltip, while that meeting is recording or summarising, and when its audio is gone.

- A ticked action item (`- [x]`) stays ticked in the new summary when its text matches, ignoring case, spacing and a closing full stop.
- The Inbox scan reads the new summary again and adds no copy of an item it filed before. An item you removed stays removed.
- A name you typed for a voice that isn't in the voice store isn't kept, because the new transcript is built from the voice store and the audio.

## Meetings on several devices

A meeting you record on one of your paired devices shows on the others with its title, notes, transcript and summary. Each meeting in the Transcripts list and on the iPhone's Meetings screen has an icon and the name of the device that recorded it, such as MacBook Pro or iPhone.

Four things sync between your paired devices: the meeting's title, notes, transcript and summary, its compressed audio ([Audio on every device](#audio-on-every-device)), the **Keep recordings** choice ([Keep recordings](#keep-recordings)) and your named speaker voices ([Voiceprints](#voiceprints)). Audio and voices go to the devices you paired and nowhere else. A device syncs only with the devices it is paired with, so with a phone paired to Mac A and Mac A paired to Mac B, B gets the phone's meetings through A.

Each meeting is transcribed and summarised once, on the device you chose ([Where a meeting is processed](#where-a-meeting-is-processed)), and the other devices show that text. They do not make it again. **Regenerate** with the audio works on a device that holds the meeting's audio and is the one that processes it. Rename a meeting on any device and the new title reaches the others. Delete it on one device and it is deleted on all of them, even if another device renamed it first. On a Mac the deleted meeting's folder goes to the Trash.

A meeting that existed before you paired shows the device you recorded it on.

### Audio on every device

The audio of a meeting syncs too, in both directions, after the transcript and the summary. It is compressed first (AAC, about 14 MB an hour for a room meeting and about 21 MB for a call, instead of 115 MB of WAV for each track; a call's two sides stay on the left and right channel), so every device can play every meeting. Open a meeting and press play. Until the audio has arrived, the meeting shows its transcript and summary and says "The audio has not synced yet from" and the name of the device that recorded it. A transfer that is cut off goes on from where it stopped the next time the devices sync, and the file is stored once. The device that recorded the meeting keeps the compressed file as its recording, so you can still make the transcript again there. To sync, pair the devices as [Several devices](/docs/iphone/#several-devices) describes.

### Compressed recording

When a meeting is done, ironpet keeps one file, `audio.m4a`, and deletes the WAV chunks. A call is stored as stereo AAC at 16 kHz and 48 kbit/s, about 21 MB an hour, with your microphone on the left channel and the other side on the right. A room or imported meeting is mono at 32 kbit/s, about 14 MB an hour. Because the two sides stay on separate channels, **Regenerate** can still tell Me and Them apart, and room meetings still get speaker recognition. The players on the Mac, the iPhone and the desktop app mix the two channels to the middle, so every voice plays in both ears.

The clean-up runs at launch, once a day, after a sync and when a recording, a regeneration or an import ends. It deletes the chunks of a meeting only when the transcript has speech and no `(not transcribed: ...)` line, and the compressed file opens, reads to its end, has the right number of channels and is as long as the recording. If any of that fails, the chunks stay. A meeting that is recording, regenerating or importing is left alone until the next run. An older call that has only a mixed mono `audio.m4a` next to its chunks gets a stereo file first, and its chunks go after that. A mono file that has no chunks next to it stays as it is, and its two sides cannot be told apart again.

### Keep recordings

**Keep recordings** (Settings → Meetings on the Mac, Settings → Meetings on the iPhone) sets how long a device keeps the audio of a meeting: 7 days, 30 days, 90 days or Forever. The default is 30 days. The time counts from when the meeting started.

Each device deletes its own audio once a meeting is older than that, at launch and then once a day. On a Mac that is the compressed file and any WAV chunks still in the meeting's folder. On an iPhone it is the compressed file. The meeting, its transcript and its summary stay, and the meeting shows "The recording was removed after the time set in Keep recordings" where the player was. After the audio is deleted, **Regenerate** with the audio is no longer available for that meeting.

The choice syncs, so changing it on one device changes it on all of them, and each device applies it to its own audio. A device does not fetch the audio of a meeting that is already older than the limit. A meeting that has no transcript yet keeps its audio, whatever its age, because the transcript is made from it. Forever deletes nothing. If you choose a longer time later, a device fetches again the audio it still lacks from a device that has it, but audio that every device deleted is gone.

### Where a meeting is processed

Each meeting is transcribed and summarised once. A meeting recorded on a Mac goes to the [job host](/docs/iphone/#job-host), the Mac that runs the background jobs, so a meeting from a Mac that is not the host waits for the host and then shows the same text on both. On the iPhone, **More → Settings → Meeting processing** picks **On this iPhone** or **On** your job host. The iPhone choice is offered only when the speech to text model, the speaker labels model and a summary model (an API key for the summary provider) are all installed, and the row names what is missing. An iPhone that knows no Mac processes its meetings itself, and they wait for the models until they are installed. With the Mac chosen, a meeting that is not done yet reads "Waiting for <Mac name> to make the transcript." while the Mac is out of reach, and the transcript and summary appear on the iPhone after the next sync. If you change the setting while a recording is running, the setting at the moment you stop decides. A Mac that was not the host when it recorded a meeting processes that meeting itself if you make it the host later. Only the job host adds a meeting's action items to the Inbox.

## Room meetings from your calendar

With **Suggest recording room meetings** on (Settings → Meetings), your pet reads your calendar on this Mac every 30 seconds. From 5 minutes before an event starts until 5 minutes after, an event that has a location and no call link gets one bubble: "Record in the room" or "Not now". "Record in the room" starts a room meeting named after the event, the same as choosing Room in the picker and pressing Start. Nothing starts without that press.

- A Zoom, Teams, Google Meet, Webex, Whereby, GoTo, BlueJeans, Chime, Jitsi, FaceTime, Skype or similar link in the location, the URL or the notes means the event is a call, so there is no room suggestion. The call offer for the microphone is unchanged.
- An event with no location, and an all-day event, gets no suggestion.
- Each event is suggested once. Dismissing or ignoring the bubble does not bring it back. No suggestion appears while a meeting is being set up, recorded or wrapped up.
- macOS asks for calendar access when you turn the setting on, and the setting stays off if you refuse, and Settings → Meetings shows "Calendars: not allowed" with a link to Settings → Permissions. The same page shows a line for Microphone, Screen & System Audio Recording or Accessibility while one is not allowed. ironpet reads titles, times, locations, URLs and notes, changes nothing in your calendar, and keeps none of it.

## Settings

| Setting | `config.json` key | Notes |
| --- | --- | --- |
| Meeting transcripts | `meetings.enabled` | Default off |
| Summary agent | `meetings.summaryAgent` | An ACP agent id such as `"claude"` or `"cursor"`. Settings lists the installed agents |
| Summary model | `meetings.summaryModel` | A model id the agent reported in the chat. Unset uses the agent's default. Settings offers the models the agent listed the last time it ran in the chat |
| Summarize automatically | `meetings.autoSummary` | Default on. Off means no agent runs |
| Offer to record calls | `meetings.offerToRecordCalls` | Default on, and applies only with meetings on |
| Suggest recording room meetings | `meetings.suggestRoomRecordings` | Default off, and applies only with meetings on. Turning it on asks macOS for calendar access. See [Room meetings from your calendar](#room-meetings-from-your-calendar) |
| Never treat as a call | `meetings.ignoredMicApps` | Default empty. Bundle id prefixes, with at least two dot-separated parts such as `com.example.dictate`, of apps whose microphone use isn't a call, for example dictation apps. They get no call offer and don't hold back spoken replies. Siri, Apple dictation and Wispr Flow are always ignored. Works with meetings off |
| Recognise speakers in meetings | `meetings.recogniseSpeakers` | Default off. See [Recognising speakers](#recognising-speakers) |
| Transcript length | `meetings.transcriptCharacters` | Default 300,000, from 20,000 to 2,000,000. The summary reads the last this many characters. A longer transcript is cut at the start, and the summary says so |
| Keep recordings | none, synced between devices | 7 days, 30 days, 90 days or Forever. Default 30 days. Stored in the sync log rather than `config.json`. See [Keep recordings](#keep-recordings) |
| Start or stop shortcut | `hotkeys.meeting` | No default. Registered only while meetings are on. Set it in **Settings → Keyboard shortcuts** |
| Last recorded app | `meetings.lastApp` | Written by ironpet: a bundle id, or `"all"` |

## Recognising speakers

With **Recognise speakers in meetings** on, ironpet splits the Them track into individual speakers on your Mac, after each chunk is transcribed. Lines read `Speaker 1: …` until you name the voice. The Me track is never split. A room meeting has no Me or Them, so its one Room track is split instead.

### Models

The first time you turn the switch on, ironpet downloads about 21 MB of Core ML models from Hugging Face into `~/Library/Application Support/FluidAudio/Models` and compiles them. Settings shows the progress, then "Ready". Turning the switch off and on again doesn't download them again.

A meeting never downloads anything. When the models are missing, the meeting runs as it does with the switch off.

### Naming voices

When a meeting is done, a bubble says new voices were found, with a **Label speaker voices** button that opens Settings → Meetings. There, each unnamed voice that spoke for 3 seconds or more is listed with its talk time, a clip of up to 5 seconds, one transcript line and a name field. Closing the bubble keeps the list until the next meeting starts.

- **Ignore** and **Two people mixed** stop ironpet asking and keep the voice out of the store.
- Naming a voice rewrites `transcript.md`. The list then offers **Regenerate summary**, which runs the summary again with the new names. Nothing runs until you press it, and the old summary is kept as `summary.prev.md`.

### Names from the Zoom window

When you record the Zoom app with **Recognise speakers in meetings** on, ironpet reads the Zoom meeting window through Accessibility once a second, and only while the recording runs. It keeps each participant's name, whether their microphone is on, and the time. It reads no chat, shared screen or video. It needs the Accessibility permission ironpet already uses for other features, so no new prompt appears.

A voice with no stored voiceprint and no name from you gets the name Zoom showed while it spoke, when that name covers more than half of the voice's speaking time.

- **Speaker view.** Zoom promotes the person talking to the large tile, so ironpet uses that tile's name when their microphone is on. Zoom never promotes you.
- **Gallery view.** Zoom draws a green frame around the tile of the person talking, and ironpet uses that tile's name. When the frame is on no tile or on two, ironpet falls back to a name only when exactly one other participant has a microphone on. Finding the frame needs the Screen Recording permission ironpet already uses for screen reading, and ironpet never asks for it here. Without it, only the fallback applies. About once a second during the recording, ironpet takes a picture of the Zoom meeting window in memory, reads a few pixels along each tile's edge, and drops the picture. It saves and sends no picture.
- **Otherwise.** The voice stays `Speaker N`. ironpet never guesses a name: a window it cannot read, a tile it does not understand, two participants speaking, or a name that is not a clear majority all leave the voice unnamed.

A stored voiceprint always wins, and a name you give is never replaced. Names must match exactly, so "Tomas" and "Tomás" are two people. This works with Zoom set to English, because ironpet reads Zoom's English labels.

### Names from the Teams window

When you record the Microsoft Teams app with **Recognise speakers in meetings** on, ironpet reads the Teams meeting window through Accessibility once a second, only while the recording runs. It keeps each participant's name, taken from the tile's label without the "(Guest)" tag, and the time. It reads no chat, shared screen or video, takes no picture and needs no Screen Recording permission.

Teams marks the tile of the person talking in both the gallery and the speaker view, and ironpet uses that tile's name. A voice with no stored voiceprint and no name from you gets the name Teams showed while it spoke, when that name covers more than half of the voice's speaking time.

- **Never you.** A marked tile with your own name is not used.
- **Otherwise.** The voice stays `Speaker N`. ironpet never guesses a name: a window it cannot read or that is minimised, a tile it does not understand, two people marked at once, or a Teams update that changes the marker all leave the voice unnamed.

A stored voiceprint always wins, and a name you give is never replaced. Names must match exactly. This works with Teams set to English, because ironpet reads Teams' English labels, and with the new Teams app only.

### Names from the Google Meet tab in Chrome

When you record Google Chrome with **Recognise speakers in meetings** on, ironpet reads the Meet call page through Accessibility once a second, only while the recording runs. It reads only a Chrome window whose active tab is the Meet call. Other tabs, other windows, the tab strip and the address bar are never read. It keeps each participant's name, taken from the name label on the tile, and the time. It reads no chat, captions, People panel or shared screen, takes no picture and needs no Screen Recording permission.

Meet marks the tile of the person who spoke last, and ironpet uses that tile's name. The mark stays on a tile while nobody speaks, so ironpet looks at it only at the times a voice speaks. A voice with no stored voiceprint and no name from you gets the name Meet showed while it spoke, when that name covers more than half of the voice's speaking time.

- **Never you.** A marked tile with your own name is not used. ironpet finds your tile by its camera picture, or as the small floating tile, so a layout where it cannot find your tile names no one.
- **Otherwise.** The voice stays `Speaker N`. ironpet never guesses a name: a Meet tab that is not the active tab of its window, a minimised window, a tile it does not understand, two people marked at once, or a Meet update that renames the marker all leave the voice unnamed.

A stored voiceprint always wins, and a name you give is never replaced. Names must match exactly. This works with Meet set to English, because ironpet reads Meet's English button labels when a tile shows them, and it was checked against the grid layout and the one-person layout. The Spotlight and Sidebar layouts, screen sharing and calls of more than three people are not checked yet.

### Next meetings

| Match with a stored voiceprint | Result |
| --- | --- |
| Cosine similarity 0.70 or more, and 0.10 ahead of the second best | The voice gets the name |
| 0.55 to 0.70 | ironpet suggests the name and asks you |
| Below 0.55 | It stays `Speaker N` |

These numbers are in `SpeakerThresholds` (`Meeting/SpeakerMatcher.swift`) and come from one measured meeting.

### Voiceprints

The voice store keeps, per named person, one centroid of 256 numbers, their name, their seconds of speech and the number of meetings they were in. No audio is stored. It lives in `~/Library/Application Support/IronPet/voices.enc`, AES-GCM encrypted with a key in the Keychain item `ironpet.voiceprints`. A voice is added only when you name it and it has 10 seconds of speech or more.

Named voices sync to the devices you have paired, and nowhere else. A meeting your iPhone transcribes recognises the people your Mac has learned, and the other way round. Each device keeps the voices in its own encrypted store, and the sync log holds a voiceprint only encrypted under that device's key. If you named the same person on both devices, the two voices become one, with the speech of both. A voice made with another speaker model is ignored by the device it reaches. See [iPhone](/docs/iphone/).

- **Forget this voice** and **Forget all voices** in Settings delete entries at once, and on your paired devices the next time they sync.
- **Rename** in Settings changes a voice's name for later meetings, and rewrites it in the transcript labels and summaries of the past meetings where that voice spoke. A meeting where the name only appears in spoken text is left alone.

Voiceprints are biometric data about people who haven't consented, so tell them.

### Credits

- [FluidAudio](https://github.com/FluidInference/FluidAudio), Apache-2.0, runs speaker diarization on your Mac.
- The diarization models FluidAudio downloads on first use are the pyannote speaker-diarization community-1 pipeline and WeSpeaker embeddings, converted to Core ML by FluidInference ([speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml)), CC-BY-4.0.
