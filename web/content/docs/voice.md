---
title: Voice
description: Dictate to your pet with Wispr Flow or voice notes, hear its replies, talk to the chat, and dictate into any app.
section: Features
order: 7
---

You can talk to your pet instead of typing, and it can answer out loud. Wispr Flow works with no setup. Voice notes, dictation in other apps and talking to the chat are off until you turn on voice notes. They run on models that ironpet downloads to your Mac, or on a transcription server you choose. The choice is made in **Settings → Voice**, and the on-device models are downloaded in **Settings → Models**. Replies are read aloud only while voice mode is on, so no reply text goes to a speech server until you start voice mode or press a reply's speaker button.

**Systems.** macOS has all of it. The server on a Mac runs the on-device models for voice notes, dictation, spoken messages and spoken replies, and reads Wispr Flow's history. On Linux and Windows the wake word, the dictation shortcut, the voice pill and the spoken conversation work in the desktop app. The server there runs speech to text, spoken replies and speaker recognition on its own computer with models you download (see [On a Windows or Linux server](#on-a-windows-or-linux-server)), or sends transcription to a voice key from Settings, API keys. Wispr Flow's history is Mac only. Esc from another app ends a spoken conversation on macOS and Windows, and not on Linux.

## Wispr Flow

Hold <kbd>fn</kbd> with [Wispr Flow](https://wisprflow.ai) while the chat is open. The dictation is sent automatically.

## On-device voice

The **Speech models** section of **Settings → Voice** has a switch between **This Mac** and **A speech server**. On **This Mac**, voice notes, dictation, spoken messages, meeting transcripts and spoken replies run on models that ironpet downloads once. After the download, voice needs no server and no network. Voice shows two pickers, **Speech to text model** and **Spoken replies model**, each with a **Manage models** link. The downloads, sizes and Delete buttons are on **Settings → Models**. Voice shows the Server section only for **A speech server**. Switching hides the other group and keeps its values, and a running download continues.

**Settings → Models** lists every model ironpet downloads in three groups: **Speech to text**, **Text to speech** and **Speaker labels**. Each row shows the model's size, its state ("Not downloaded", a progress percentage, "Downloaded" or the error), "Runs on this Mac", its grades and speed, and a memory rating that says "not rated" until a source publishes a number. A row has **Download**, **Cancel**, **Retry**, **Delete** (icon buttons with a tooltip on Windows and Linux) and, for a downloaded model you are not using, **Use for this**. **Use for this** writes the same setting as the picker and never deletes the model you used before. Under a speech server the Speech to text and Text to speech groups show "In use: the speech server at <address>".

A row that is in use says so, for example "In use: dictation, voice notes, voice mode, meetings". Parakeet also lists the wake word, and the desktop agent when its speech to text runs on this Mac. **Delete** on a model that is in use asks first and lists each use. Deleting a model that nothing uses needs no confirmation. Voice input (dictation, voice notes, voice mode and meetings) needs only Kokoro and the speech-to-text model you chose. The wake word, the desktop agent and live text need Parakeet. Without Parakeet, voice input works with no live text, and a feature that needs it says "Live text needs Parakeet. Download it in Settings > Models." With no speech-to-text model at all, voice input says "Voice input needs a speech-to-text model. Download Whisper Large v3 or Parakeet in Settings > Models." Deleting the model you chose keeps your choice: the pickers say "No speech-to-text model set. Download one or pick another in Models.", and dictation fails as "not set up" until you download it again or pick another. ironpet never switches to Parakeet for you.

**In the desktop app.** **Settings → Models** in the desktop app lists the same groups and models as the Mac, with the same buttons and the same confirmation before a model in use is deleted. The models run on the computer the server runs on, so the page begins with a line that names that computer, such as "Models run on studio, the computer this app is connected to. A download is stored there.", and **Download** stores the files there, not on the computer you are sitting at. The page reads the server's disk and starts no download until you press **Download**. While a download runs, the page updates every two seconds, and **Cancel** stops only that model. **Use for this** changes the choice in **Settings → Voice** too. **Settings → Voice** keeps the **Voice runs on** switch, the engine picker and a **Manage models** link. A server that cannot run the models, such as a Windows or Linux server without its speech helper, makes the page say "On-device models are not available on <computer>" and link to **Settings → Voice**. A server that is older than the app has no per-model routes, so the page lists the models it has, can download and cancel them, and deletes only Whisper Large v3 Turbo.

| Model | Used for | Download |
| --- | --- | --- |
| Parakeet TDT 0.6B v3 | Speech to text. The same model as the default mlx-audio server | About 500 MB |
| Kokoro 82M | Text to speech, with 28 American and British English voices | About 110 MB |
| Whisper Large v3 Turbo (optional) | Speech to text, better for Serbian and Croatian | About 630 MB |
| Whisper Large v3 (optional) | Speech to text, the full Whisper model | About 626 MB |
| Supertonic-3 (optional) | Text to speech, speaks 31 languages | About 175 MB |

Nothing downloads until you press **Download** on **Settings → Models**. Each model row says "Not downloaded" until its files are on disk, and has its own **Download** button, progress and size on disk. ironpet checks the disk each time the pane opens, so a model whose files were deleted shows as not downloaded again. If a download fails or is interrupted, the row shows the error with a **Retry** button: files already fetched are kept and continue where they stopped. A long reply is read in pieces, cut at sentence ends and then at commas, with emoji, links, paths, file references and code in backticks left out. Short words in backticks, such as `Desktop control`, are read. If the model cannot read one piece, that piece is skipped, the others still play and the log names the length of the piece that failed. The red error shows only when nothing of the reply could be read. If the speech model cannot run even a short plain sentence, such as after a truncated download, its row shows as failed with **Retry**, and Retry downloads it again. **Delete** removes one model and frees its space. Deleting Parakeet or Kokoro also takes the on-device engine away, so voice shows as not set up until you download it again.

**Whisper Large v3** is the full model that Turbo is distilled from. Its row works like Turbo's, with its own **Download**, size on disk and **Delete**, in its own folder, `~/Library/Application Support/IronPet/WhisperKit-large-v3`. It is slower than Turbo and holds more memory, and it detects the language like Turbo. Choosing one Whisper model unloads the other.

**Whisper Large v3 Turbo** is a second speech-to-text engine. Parakeet stays the default. Its row on **Settings → Models** has its own **Download**, progress, size on disk and **Delete**. Once it is downloaded, **Speech to text model** offers it next to Parakeet. Both engines detect the language you speak, so there is no language setting. Serbian text always comes back in Latin script. Voice notes, dictation, spoken messages and meeting transcripts use the engine you pick, and the next one after a switch does. Switching back to Parakeet releases Whisper's memory. The wake word keeps using Parakeet. The first time Whisper loads on a Mac, Core ML compiles it for that chip, which takes a minute or more, and Settings shows "Preparing Whisper for this device…". ironpet loads the chosen engine when it opens and when it comes to the front, so a dictation does not wait for it. The files are in `~/Library/Application Support/IronPet/WhisperKit`, from `argmaxinc/whisperkit-coreml` on Hugging Face, and loading them needs no network.

**Choosing a model.** Every model row shows a one-line description, a grade per language, speed bars and its size. The grade (A to F) comes from the model's published word error rate: under 5 % is A, under 10 % B, under 20 % C, under 30 % D, and more is F. A language with no published number shows "?" and a language the model does not support shows a dash. Speed is 1 to 4 bars from the time a model takes to turn 30 seconds of speech into text, or to speak one phrase: under 2 s is four bars, then 3.5 s, 7.5 s and over. A model with no published speed shows "Not rated". The "?" next to **Speech to text** on **Settings → Models** opens the full legend. Rows grade English, German and Croatian, the languages the published benchmarks cover, and a row with more than five languages shows one overall grade instead. The grades come from model cards and FluidAudio's benchmarks. Kokoro scores 0.68 % word error on English and Supertonic-3 1.02 %, and neither has a published German or Croatian number. ironpet only switches models when you do: the text of a reply and a missing download never change the model you picked.

**Supertonic-3** is a second text-to-speech model. Kokoro stays the default, and the main **Download** button and onboarding never fetch it. Its row on **Settings → Models** has its own **Download**, progress, size on disk and **Delete**, which deletes only Supertonic-3. Once it is downloaded, **Spoken replies model** offers it next to Kokoro and the **Voice** list shows its ten voices, Female 1 to 5 and Male 1 to 5. Switching back to Kokoro restores a Kokoro voice and releases Supertonic-3's memory. Supertonic-3 reads the language of each text it speaks (German, Croatian and the other 29 it supports) and falls back to its language-neutral setting when the text is too short to tell. If you choose it and it is not downloaded, replies fail as "not set up" and Kokoro does not speak instead. On the Mac, Delete on the chosen model asks first and leaves your choice in place. On the iPhone, Remove is off while it is the chosen model.

On-device voice needs a Mac with Apple silicon. On an Intel Mac, Settings says so and the speech server stays the only choice. The on-device models read WAV audio, so voice from Telegram, which arrives as Opus, is converted first when macOS can decode it. The word list's spelling fixes still apply, but its `prompt` hint is only sent to servers.

Choosing **A speech server** keeps everything below as it was. Existing configs stay on the server (`voice.provider` is `server`) until you switch.

| Setting | `config.json` key | Notes |
| --- | --- | --- |
| Voice runs on | `voice.provider` | `server` (default) or `onDevice`. With `onDevice`, the base URL, models and API key are ignored |
| Speech to text engine | `voice.transcriptionModel` | `parakeet-ultra` (default), `whisper-turbo` or `whisper-large-v3`, which count only once downloaded. Used with `onDevice` |

## On a Windows or Linux server

A Windows or Linux server runs speech on its own computer with a helper program, `ironpet-speech`, that sits beside the server. It uses the processor only. It needs a 64-bit Intel or AMD processor with AVX2 (or a 64-bit Arm processor on Linux) and about 1.5 GB of free disk for all four models. **Settings → Models** in the desktop app lists them, with the same buttons as for a Mac:

| Model | Used for | Download | License |
| --- | --- | --- | --- |
| Whisper Small | Speech to text. The default | About 488 MB | MIT |
| Whisper Large v3 Turbo | Speech to text, the most accurate one. A 5-bit build | About 574 MB | MIT |
| Supertonic-3 | Spoken replies, 31 languages, ten voices (Female 1 to 5, Male 1 to 5) | About 401 MB | BigScience OpenRAIL-M, with use restrictions |
| WeSpeaker ResNet34 | Telling voices apart in meetings | About 27 MB | CC BY 4.0 |

Nothing downloads until you press **Download**. The files go to `speech-models/<model>/` in the server's data folder, each from a fixed revision and checked against a SHA-256 value, so a changed or damaged file is deleted and the download fails with the reason. A download that stops continues where it ended. Supertonic-3's license has use restrictions. Read them at `huggingface.co/Supertone/supertonic-3` before you download it.

A server whose config names no voice provider and that has no voice key starts on these models: `voice.provider` is `onDevice`, `voice.transcriptionModel` is `whisper-small` and `speech.onDeviceModel` is `supertonic-3`. Until you download a model, dictation and spoken replies fail with "not set up" and say where to download it. A server with a voice key, or a config that names a provider, keeps what it had. The online service stays a choice: pick **A speech server** under **Settings → Voice**, and the helper is not started. While voice runs on this computer, audio and text never leave the server's computer. The helper opens a network connection only to download a model, from the addresses above.

The helper starts with the first request, unloads its models after ten idle minutes and ends when the server stops. The wake word runs in the desktop app, so the Models page on a server does not mention it. The voice agent of a Windows or Linux server reads its recordings with the model picked there, when no voice key is set. Parakeet and Whisper Large v3 are Mac models. A config that names one of them uses the Whisper model that is downloaded on a server, Small first.

**How well it hears.** The numbers below come from `desktop/speech/tests/wer.rs`, an ignored test that speaks five fixed sentences per language with Supertonic-3 (a female and a male voice in turn) and lets each Whisper model hear them again. The voices are synthetic and the audio is clean, so these are best cases, not what a phone call gives. Serbian is spoken with the Croatian voice, and its words are compared without diacritics.

| Model | English | German | Serbian |
| --- | --- | --- | --- |
| Whisper Small | 0 % (0 of 56 words) | 2 % (1 of 50) | 16.7 % (8 of 48) |
| Whisper Large v3 Turbo | 0 % (0 of 56) | 2 % (1 of 50) | 0 % (0 of 48) |

Whisper Small mishears Serbian more often than the Large model, so pick Large for Serbian and Croatian. Serbian text always comes back in Latin script. Speed depends on the processor and was not measured on an Intel or AMD one. On a Mac with Apple silicon, the Large model took several times as long as Small for the same sentences, and the first request after a start also loads the model.

**Speaker names.** With **Recognise speakers in meetings** on, the helper transcribes a call's chunk, embeds each stretch of speech of one second or more and joins stretches whose voices are at least 0.70 alike (cosine similarity) into one speaker. On six made-up voices, one voice scored 0.75 to 0.89 against itself and two voices at most 0.62 against each other. Voiceprints a Windows or Linux server stores are tagged with its own model, so a Mac that shares the same database neither reads nor deletes them.

## Voice notes

Voice notes are off by default. With **A speech server** chosen, ironpet ships no speech model, and downloads the on-device ones only when you press Download. It records the microphone as a 16 kHz mono WAV and posts it to any server that speaks the OpenAI transcription API (`POST {baseUrl}/audio/transcriptions`, with `file`, `model` and `response_format=json`). With the feature off, the microphone is never opened, no permission is requested and nothing is sent.

Turn on **Voice notes** under **Settings → Voice → Talk to …** (your pet's name), then fill in the **Server** section below it:

| Setting | `config.json` key | Notes |
| --- | --- | --- |
| Voice notes | `voice.enabled` | Default off |
| Base URL | `voice.baseUrl` | Default `http://localhost:8000/v1`. Without `/audio/transcriptions` |
| Transcription model | `voice.model` | Default `mlx-community/parakeet-tdt-0.6b-v3`. Sent as the `model` field |
| API key | none | Optional. A drop-down of the keys in **Settings → API keys**, with **Add new key…**. The value stays in the Keychain, never in `~/.ironpet` |
| Voice shortcut | `hotkeys.voice` | Default <kbd>⌥⌘V</kbd>. Registered only while voice notes are on. Change it in **Settings → Keyboard shortcuts** |
| Dictation shortcut | `hotkeys.dictation` | Default <kbd>⌃⌥Space</kbd>, empty turns it off. Any key combination with ⌘, ⌥ or ⌃, a function key, <kbd>§</kbd> alone or with modifiers, or `fn` for Fn hold-to-talk. Registered only while voice notes are on. See [Dictation in other apps](#dictation-in-other-apps) |
| Hold to talk | `voice.holdToTalk` | Default on: hold the shortcut to record and release to transcribe. Off: press once to start and again to stop |
| Remove filler words | `voice.removeFillerWords` | Default on. Takes "um", "uh" and stutters out of every transcript. See [Filler words](#filler-words) |

**Test connection** sends a one-second tone and shows the server's answer or the error.

| Provider | Base URL | Model |
| --- | --- | --- |
| OpenAI | `https://api.openai.com/v1` | `gpt-4o-mini-transcribe` |
| Groq | `https://api.groq.com/openai/v1` | `whisper-large-v3-turbo` |
| Local [mlx-audio](https://github.com/Blaizzy/mlx-audio) (Apple Silicon) | `http://localhost:8000/v1` | `mlx-community/parakeet-tdt-0.6b-v3` |

For the local option, start the server yourself. It needs no key:

```bash
uvx --from "mlx-audio[server]" mlx_audio.server
```

To also hear [spoken replies](#spoken-replies) from the same local server, start it with the Kokoro command shown there instead.

### Recording a voice note

Click the microphone button in the chat input (click again to stop), or use the voice shortcut: hold and release, or press to start and press again to stop, depending on **Hold to talk**. The first recording makes macOS ask for microphone access.

The chat input has two voice controls. The microphone on the right records a voice note. The capsule inside the field shows the waveform while the field is empty, and a click starts voice mode (below). Once you type something or attach a file, the capsule becomes Send, and it goes back to the waveform when the field is empty again. While a reply is being written the capsule is Stop. While voice mode runs the capsule is hidden and the input looks like recording a voice note (see below). The microphone is off while voice mode runs.

From the press until the microphone delivers its first sound, the input shows "Opening microphone…" with Cancel and no timer. A Bluetooth headset can take a few seconds to open. The elapsed time, the 5 minute limit and the 0.3 second minimum all count from the first sound, and Stop, Cancel, <kbd>Esc</kbd> or letting go of a hold-to-talk shortcut while it opens discards the recording. The same state shows in the dictation pill. While the [wake word](#wake-word) is listening, a voice note and a dictation record from its open microphone instead of opening a second one, so they start at once even on a Bluetooth headset, and "Hey <name>" does nothing until the recording ends.

While recording, a waveform with the elapsed time replaces the whole input, with only Stop and Cancel left. <kbd>Enter</kbd> stops and transcribes and <kbd>Esc</kbd> cancels. While transcribing, the input shows a spinner and Cancel. ironpet starts transcribing while you still talk: once a pause follows at least 4 seconds of audio it sends that part to the server and carries on, so only the last stretch is left when you stop. This applies to voice notes, dictation, voice mode and the phone. If the server rejects a part, ironpet sends the whole recording in one request instead. A note is cut off after 5 minutes. If the server is unreachable or answers with an error, the chat shows the error with a **Retry** button that sends the same recording again.

The transcript goes into the chat input for you to edit, or is sent right away when **Send voice notes automatically** is on in the chat's settings menu (on by default). Pasted, typed and Wispr Flow text is never sent automatically. A message sent from a voice note runs on the chat's [voice model](/docs/chat/#a-separate-model-for-voice) when you set one.

## Dictation in other apps

With voice notes on, press the dictation shortcut (<kbd>⌃⌥Space</kbd> by default) in any app, speak, and press it again (or press <kbd>Enter</kbd>) to type the transcript at the cursor. A small dark pill with a recording dot, a dotted level meter and a close button shows while it records, at the bottom middle of the screen above the Dock, in your macOS accent colour. Drag it anywhere and it opens there next time, also after a restart. If that screen is gone or smaller, the bar stays inside the visible area. Right-click it and choose Reset position to bring it back to the bottom middle. <kbd>Esc</kbd> or the close button discards the recording and types nothing.

Change or clear the shortcut in **Settings → Keyboard shortcuts → Dictation**. Besides the usual keys, the recorder accepts <kbd>§</kbd> (the ISO key left of 1) alone or with modifiers, and the JIS keys Yen, Underscore, Keypad Comma, Eisu and Kana with a modifier.

### Using Fn

To use Fn instead, click **Use Fn** next to the Dictation row in **Settings → Keyboard shortcuts** (`hotkeys.dictation` is then `fn`). Hold Fn, speak, and release to type the transcript. A tap shorter than 0.3 seconds starts recording and the next tap stops it. Fn pressed together with another key cancels a recording that press started.

macOS asks for Input Monitoring only when you choose Fn, and ironpet installs a listen-only event tap only while Fn is chosen. It never consumes Fn, so Fn with other keys and the emoji picker keep working. If a tap on the Globe key opens the emoji picker, turn the Globe key's own action off in System Settings → Keyboard.

### Where the text goes

The text goes in through Accessibility. In a web editor inside a Chromium or Electron app, such as Discord or Gmail in Chrome, ironpet pastes instead, because an Accessibility write leaves the editor's cursor state stale. If the app ignores an Accessibility write, or has no Accessibility text field as in many terminals, ironpet pastes it with <kbd>⌘V</kbd> and puts your earlier clipboard back, unless you copied something else in the meantime. Password fields never get text. When the app does not read the paste, or Accessibility isn't allowed, the transcript stays on the clipboard and a notice says so.

Dictation uses the same transcription server as voice notes and needs Microphone and Accessibility access. While either is not allowed, Settings → Voice shows a line such as "Microphone: not allowed" with a link to Settings → Permissions, where you allow it. It doesn't touch the chat's own voice note.

## Filler words

Settings, Voice has a **Remove filler words** switch, on by default. It cleans the final text of every transcript: voice notes, dictation, spoken messages, meetings and voice from the iPhone app. A message you say to the chat, in voice mode or to the desktop agent's microphone, is cleaned too before it reaches the chat. Live captions while you speak are not cleaned. The switch is the same on the iPhone, under More, Settings, Voice. It runs on the device after the speech model, with no extra model and no network request.

Two kinds of filler go:

- Sounds that are not a word in any language. Drawn-out "eee", "aaa", "yyy", "ööö", "ăăă", "эээ", "ммм", "εεε" and "μμμ", and "uh", "uhm", "umm", "hm", "hmm", "mmm", "хм". These go in every language, also on Automatic.
- Sounds that are fillers in one language and a real word in another. English "um", "er" and "ah", German "äh" and "ähm", French "euh", and similar lists for 24 European languages. These go only when the transcript is in that language. ironpet takes the language from the speech model when it reports one (Whisper does) and otherwise detects it from the text of each recording or meeting chunk, so a meeting that switches language is cleaned chunk by chunk. A text of fewer than three words, not counting fillers, or one the detector is unsure about gets only the first kind. Filler tokens are set aside before the language is detected, so a short sentence such as "Um, we ship on Friday." is recognised. No setting is read. Serbian that a model writes in Cyrillic is converted to Latin script, found by its letters ђ, ћ, љ, њ and џ. German "um" ("at") and Portuguese "um" ("a") stay.

A word said three or more times in a row becomes one: "I I I I want" is "I want". Two repeats such as "no no" stay. A comma or full stop that follows a filler goes with it, and the next word takes the capital when the filler opened the sentence: "Um, so I think" is "So I think".

Real words that people use as fillers, such as "like", "also", "well" and "ovaj", stay. Removing them needs a model that reads the sentence.

An older config or phone setting that holds a dictation language still loads, and the value is ignored.

## Word list

Voice input spells your own names and terms correctly. Open Settings, Voice, Word list, and add a term such as a product, a tool or a teammate. Next to it you can add how the recording usually gets it wrong, for example "length fuse" for Langfuse. Separate several forms with commas.

People, projects, organizations and tools that ironpet already remembers count as known terms without being added. Terms shorter than three letters from memory are skipped.

Every voice path on the Mac uses the list: voice notes, dictation, spoken messages, voice from the iPhone app and meeting transcription. The terms go to the transcription server as its `prompt` field, up to 200 terms or 800 characters, and servers that ignore the field are fine. After transcription, ironpet fixes a run of up to four words in two cases. The run matches a form you listed, or it is one edit away from a known term of six letters or more (two edits for ten letters or more), or differs only in spacing and case, like "iron pet" for IronPet. It leaves a run alone when two terms match it equally well. Ordinary words are not touched, and a plain name such as "Will" is not forced onto the word "will".

The correction runs on your Mac and takes at most 150 ms. If it fails or runs longer, the transcript arrives as the server wrote it. The list is stored in `~/.ironpet/ironpet.db` and syncs to your paired Macs and your iPhone through the change log. A term and its misheard forms are kept in the change log only encrypted, under the key of your voice store, and the newest edit of a term wins on every device. The first start of this version moves an older `~/.ironpet/word-list.json` into the database and renames it to `word-list.json.imported`. Your agents can add to the list themselves. When you say a message and the transcript gets a name wrong, such as "iron pad" for IronPet, the agent that understood you calls `word_list_add` with the right term and the misheard form, and `word_list_list` shows it the list. Spoken messages carry a `[spoken message]` line so the agent knows the words came from a recording. The agent adds only names and specific terms, and it does not mention it unless you ask. An entry an agent added shows a marker in the list, and you can edit or delete it like any other.

On the iPhone, open Settings, Voice, Word list. Type a term and, if you like, how it usually comes out wrong, then tap Add. Tap a term to edit it, or swipe it left to delete it. The phone uses the same list for dictation, voice mode and the meetings it transcribes itself: the speech model on the phone gets the terms as its prompt when it takes one (Whisper does, Parakeet does not), and the same correction as on the Mac runs on the text afterwards. A term you add on the phone reaches the Mac at the next sync, and the other way round. The phone logs a change only while the key of its voice store is loaded, and logs it later if it is not.

To fix a word once, right-click one of your messages in the chat, choose Correct a word, type what the recording heard and the right spelling, and keep Add to word list on. The word is also fixed in the chat box when the draft still has it.

## Spoken replies

Your pet answers out loud in voice mode, the same on the Mac and the iPhone. There is no setting for it. When you say a message, your pet tells the agent that its reply is read out loud and should be very brief, like a natural conversation. Your pet reads the whole reply, one sentence at a time as the agent writes it, so speech starts after the first sentence. The agent is also asked to narrate in short lines: an acknowledgement right away, a line after each command or lookup about what it found, and a line when you send a message while it works. A message the agent writes between tool calls is read as soon as it is complete, while the tools run. The full reply, links and paths included, stays in the chat.

Outside voice mode, replies to messages you type or dictate are not read on their own. In voice mode every reply is read, including the reply to a message you type or paste. A message you say while a typed turn runs turns the reading on for the rest of that turn. Every reply has a speaker button below it (shown on hover) and a **Read Aloud** menu item that reads the whole reply, in or out of voice mode.

Set it up under **Settings → Voice → … talks back** (your pet's name): pick a voice and press **Preview**. Spoken replies use the server, base URL and key from [Voice notes](#voice-notes), with their own model (**Speech model** in the **Server** section) and voice (`POST {baseUrl}/audio/speech`). Voice notes don't have to be on.

| Setting | `config.json` key | Notes |
| --- | --- | --- |
| Speech model | `speech.model` | Default `mlx-community/Kokoro-82M-bf16` |
| Voice | `speech.voice` | Default `am_puck`. Settings lists the model's voices when the server offers `/audio/voices` (mlx-audio does), and a text field otherwise |
| Spoken replies model | `speech.onDeviceModel` | `kokoro-82m` (default) or `supertonic-3`, which speaks only once it is downloaded. Until then replies fail as "not set up" and Kokoro does not speak instead. Choosing it sets the voice to `M1` when the saved voice is not one of its ten (`F1` to `F5`, `M1` to `M5`). Used with `onDevice` |
| Speed | `speech.speed` | Default `1.0`, from 0.5 to 2.0. Sent with each speech request |

- **Upgrading.** Older config files have `speech.speakReplies`, `speech.enabled` and `voiceMode.enabled`. All three are ignored. Replies are read in voice mode and nowhere else, whatever those keys said.
- **What is read.** The whole reply, sentence by sentence. In voice mode a typed or pasted message is read like a spoken one, and its prompt asks for a brief reply. Outside voice mode a typed or dictated message isn't read. Replies to Telegram messages and automations are never read. Code, tables, bare links, file paths, file references such as `Foo.swift:85`, code in backticks and emoji are skipped, short words in backticks are read, and links and lists are read as plain words. An agent that sends its reply only at the end is read once the reply arrives.
- **When it stops.** <kbd>Esc</kbd> in the chat, a new voice note, sending a message, pressing the talk shortcut, speaking over the reply, or the speaker button. What was not read yet is dropped. A reply isn't read on its own during a call (any other app using the microphone) or while a meeting is recording. The speaker button still works then. Apps you list under **Never treat as a call** in [Meetings](/docs/meetings/#settings) don't count as a call.
- **Where the text goes.** The reply's text goes to the base URL above, a sentence at a time. With a local server it stays on your Mac.

| Provider | Base URL | Speech model | Voices |
| --- | --- | --- | --- |
| Local mlx-audio with Kokoro (Apple Silicon) | `http://localhost:8000/v1` | `mlx-community/Kokoro-82M-bf16` | 54, such as `am_puck`, `af_heart`, `bf_emma` |
| OpenAI | `https://api.openai.com/v1` | `gpt-4o-mini-tts` | `alloy`, `nova`, `onyx`, … |

Kokoro needs the `misaki` package, which `mlx-audio[server]` doesn't install, so start the local server with:

```bash
uvx --from "mlx-audio[server]" --with "misaki[en]" mlx_audio.server
```

The same server still transcribes voice notes and meetings. The first spoken reply after the server starts downloads Kokoro (about 330 MB, once) and loads it, which takes a while. After that a sentence takes well under a second.

## Talking to the chat

Press <kbd>⌃⇧V</kbd> anywhere and talk. Your pet looks up, attentive. With the chat open, the chat input looks like recording a voice note: an x on the left, a waveform with the time since voice mode started, and a red stop button on the right. With the chat closed, a small pill by the pet shows the state and the last thing heard. When you stop talking, or press the shortcut again, what you said is transcribed and sent to the chat as a message with a microphone badge. It lands in the same thread, history and agent session as the messages you type, so the agent sees the earlier turns as context. The reply starts with a short summary that your pet reads aloud while the full answer is written in the chat.

Voice mode is a conversation. Your pet listens again right after it sends a message, without a press, and keeps doing so until you press <kbd>Esc</kbd>, or the x in the chat or the pill's button. Close the chat and the conversation goes on with the pill by your pet. Open it again and the pill gives way to the recording input. While it shows, the text field and the Stop button for a running turn are hidden, so typing waits until the x ends voice mode. The red stop button does what the shortcut does: it sends what you said so far, or ends voice mode when you have said nothing. While a message is transcribed the input shows the transcribing state of a voice note, and while it waits for the reply it looks like listening. A problem such as a refused microphone or a call shows as a message in the chat while it is open, and as a notice by the pet otherwise. Silence never ends a conversation you started with the shortcut: a long quiet only means nothing is sent. A conversation started with the [wake word](#wake-word) does end after `voiceMode.silenceSeconds` with nothing said. What you say while the agent is still working goes into the running turn at once when the agent supports that, so it can react in the same turn, and it stays on the turn's model even if you set a different voice model. An agent without that support, or one waiting for you to answer an approval or a question, gets the message when the turn ends. Either way the running turn is not cancelled, and the agent gets your messages in the order you said them. The microphone stays open while your pet reads the reply aloud, with echo cancellation on, so it doesn't hear itself. If the microphone still picks up the line being read, a transcript that is that line or most of its words is dropped before the gate, and so is a lone "Okay" or "Thank you", the lines speech models write for silence. The desktop helper runs the same checks. Start talking and the reading pauses within half a second. A small model on your Mac, the voice gate, then reads what you said and decides whether it is a request. A command or a question, with at least 89 % confidence, stops the reading, drops the rest of the reply, and what you say, from its first word, is your next message. Anything else lets the reading continue and sends nothing: a cough, noise, another voice that talks about something else, or a filler ("um", "uh", "ähm"). A filler or an empty transcript never reaches the model. The model runs on the Mac and nothing leaves it. When the pet is not reading, only a message the model is sure is noise is dropped, and so is one with no real word, with no "I didn't catch that." bubble. One reply pauses itself at most 3 times without a stop, so a pet that hears its own voice does not stall. A closing door is too short and too quiet to count at all. Every decision of the gate is one line in the unified log, category `voice-gate`, with the words private. The desktop helper's microphone uses the same gate (see the desktop agent page). If the model cannot load, any real word stops the reading. Pressing the voice shortcut cuts the reading short too. On headphones the pet's voice never reaches the microphone, so the same works. The iPhone app does the same in its voice mode. A failed turn, a call or a meeting recording ends it. It needs voice notes on, because the same server transcribes it, and it goes to the chat of the active agent, as voice notes do.

The key that ends voice mode is the row "Cancel a spoken message" in Settings, Keyboard shortcuts (`listening.cancelSpokenMessage`, Esc by default). The desktop app on macOS and Windows reads the same row and watches that key in any app. It can watch the letters, digits, F1 to F12, Esc, Return, Tab, Space and the arrow keys, with Ctrl, Opt (Alt), Shift and Cmd (the Windows key on Windows). A row that names any other key, such as punctuation, falls back to Esc, and an empty row turns the watch off. On Linux the key ends voice mode only while the chat window has the keyboard. The reply shortcut's "Cancel a reply draft" row (`listening.cancelReplyDraft`) works the same way.

### Wake word

Turn on **Start by saying "Hey <pet name>"** under **Settings → Voice → Talk to the chat** and you can start the same conversation without the shortcut. Say "Hey Ghost" (or the name you gave your pet) and the pet listens. Say "Hey Ghost, what's on my calendar" in one breath and "what's on my calendar" is sent as the first message.

In the desktop app, **Show what the wake word heard** appears under the start phrase. While it is on, the page shows "Last heard:" with the last text the speech model transcribed, whether or not it held the phrase, and "Nothing heard yet." before anything was heard. The text stays in memory. It is not written to a file, a log or the server, and it is gone when the app quits.

- **Off by default.** It keeps the microphone open while it waits, so the macOS microphone indicator is on. It needs voice notes on, and the on-device speech model downloaded under **Settings → Models**. Without the model, Settings says so and the microphone stays closed.
- **Nothing leaves the Mac before the phrase.** Your Mac finds the phrase with the on-device speech model. Audio waiting for the phrase is held in memory, never saved and never sent to a server. Only speech that starts with "Hey <name>" wakes the pet. The speech model often writes "hi", "hay" or "a" for "hey", and spells a name the way it sounds ("Bonnie" for "Bunny"), so those count too. The bare name, or the phrase in the middle of a sentence, does nothing. To see what it heard, turn on "Show what the wake word heard" under the toggle, or run `log stream --predicate 'subsystem == "ironpet" AND category == "wake-word"'` (the heard text shows as `<private>` unless you enable private data in the log). It follows a rename of your pet without a restart.
- **A second phrase for the desktop agent.** With **Start by saying "Hey <companion>"** on under **Settings → Desktop agent**, the same microphone also waits for "Hey Flame" (or Star, or Heart), which turns desktop mode on instead. One microphone listens for both phrases. If the companion's name sounds like the pet's name, the pet's phrase wins. See [Desktop control](/docs/desktop/).
- **It pauses** during calls, meeting recordings (from the press of Start until the recording stops, not while the meeting is transcribed and summarised) and while the screen is locked or the displays are asleep, and listens again when they end. The microphone is closed while it is paused, so it does not keep the Mac from going to sleep. A dictation or voice note that already uses the wake word's microphone keeps it until you finish, and the wake word pauses after that. A voice note or dictation records from its microphone and the phrase does nothing until it ends. Voice mode and meetings close the wake word's microphone before they open their own, and it opens again when they end.
- **It ends by itself.** After the conversation starts you talk turn after turn without the phrase. When nothing has been said for `voiceMode.silenceSeconds` (20 by default, 5 to 120, not counting the time a reply is being written or read), the conversation ends, a short sound plays and a bubble says your pet is waiting again. Say the phrase to start another.

<kbd>⌃⇧V</kbd> is Paste and Match Style in many Mac apps, and ironpet's global shortcut takes it over everywhere while voice notes are on. If that gets in your way, change or clear **Spoken message** under **Settings → Keyboard shortcuts**, or set `hotkeys.voiceMode` to another shortcut, or to an empty string to turn it off.

| Setting | `config.json` key | Notes |
| --- | --- | --- |
| Spoken message shortcut | `hotkeys.voiceMode` | Default `ctrl+shift+v`, registered only while voice notes are on. Config files that still hold the old default `cmd+opt+ctrl+v` move to the new one |
| Send after a pause | `voiceMode.endPauseSeconds` | Default 2.5, 1 to 10. A spoken message is sent after this long without speech. Shorter pauses keep the message going, and a second press of the shortcut sends it at once |
| Speak job updates | `voiceMode.speakJobUpdates` | Default on |
| Start by saying "Hey <pet name>" | `voiceMode.wakeWord` | Default off. Needs voice notes and the on-device speech model |
| Show what the wake word heard | desktop app only | Default off. Shown while the start phrase is on. It shows the last text the model heard, which is never saved |
| Start by saying "Hey <companion>" | `desktopControl.wakeWord` | Default off. Turns desktop mode on. Needs desktop control and voice notes |
| End a wake word conversation after | `voiceMode.silenceSeconds` | Default 20, 5 to 120, in `config.json` only. Applies only to conversations the wake word started |

- **The microphone** is open only while listening, with macOS voice processing on. <kbd>Esc</kbd>, the x in the chat or the pill's button ends voice mode. Pressing the shortcut while your pet is speaking stops it and starts listening.
- **Jobs.** When the chat starts a [background job](/docs/automations/#background-jobs) during a reply that is being read aloud, your pet says when it's done, fails or needs your OK, unless no speech model is set, or you're on a call, recording a meeting or away.
- **What a spoken message can't do.** A spoken yes never approves anything: approvals stay buttons in an alert or a bubble. A spoken message gets the same permissions as a typed one.
- **When it stays quiet.** The shortcut won't start during a call (another app holding the microphone) or a meeting recording, and stops if one starts.
- **Old voice conversations.** Conversations saved before this change are still in Chat's **Previous chats** menu, marked with a microphone.
- **Removed.** The separate voice mode switch, its model, Wispr Flow listening and the front desk agent are gone. Wispr Flow still dictates into the chat input as before.
