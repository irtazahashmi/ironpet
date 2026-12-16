# Hey Ghost model on the desktop app

The desktop app listens for "Hey <pet name>" with whisper.cpp inside its own process. The room's audio never goes to the speech server.

## Rules

- Off by default, as on the Mac. The switch is `wake_word` in the desktop settings file, not a host key, because the microphone and the model belong to this computer.
- The model is not bundled. Turning the switch on shows the size (74 MB) and a Download button. Nothing is fetched before that press.
- The file is `ggml-tiny.en.bin` from huggingface.co. It is written to `<data folder>/speech-models/whisper/`, next to the host's own speech models, through a `.part` file. Its SHA-256 must equal `921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f`, otherwise the file is deleted.
- The microphone opens only while the switch is on and the model is present. It closes during a spoken conversation, and Delete removes the model and stops listening.
- The decisions are the Mac's: `WakePhrase` is `wake_phrase.rs`, `VoiceActivity` and `UtteranceCutter` are `voice_activity.rs` (wake word tuning), and `WakeWordListener` is `wake_word.rs`. The only difference is two more spellings of "hi" (`high`, `he`) that whisper writes and the Mac's model does not.

## Why tiny.en

Measured on 82 clips made with `desktop/scripts/wake_fixtures.py` (macOS voices Samantha, Daniel, Karen, Moira, Rishi and Fred saying six phrases, plus 46 clips that must not wake: sentences with "ghost", "hey" and similar names in them, normal speech, room noise, a 120 Hz hum and clicks), release build, one Apple silicon laptop:

| Model | Size | Woke on "Hey Ghost" | False wakes | Time for 82 clips |
|---|---|---|---|---|
| tiny.en | 74 MB | 30 of 36 | 0 of 46 | 7.8 s |
| base.en | 141 MB | 32 of 36 | 0 of 46 | 16.7 s |

The false-wake rate is the same, 0 of 46, so `tiny.en` wins on half the download and half the processor time while the microphone is always open. `base.en` caught two more phrases, both spellings the matcher also misses for `tiny.en` ("Hey, goes", "HeyGhost" glued together). Forty-six negatives is a small set: it shows no false wakes on speech that is close to the phrase, not a rate per hour of a real room.

Run it again with `IRONPET_WAKE_FIXTURES=<dir> IRONPET_WAKE_MODELS=<dir with both ggml files> cargo test --release -p ironpet-desktop measure_wake_models -- --ignored --nocapture`.
