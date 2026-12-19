"""The spoken requests: `say` writes the 16 kHz 16-bit mono WAV that /test/desktop/hear-wav takes, so no ffmpeg is needed (S702)."""
import hashlib
import os
import re
import subprocess
import wave


class VoiceMissing(Exception):
    pass


def wav_name(test, voice, text):
    return f"{test}-{voice}-{hashlib.sha256(text.encode()).hexdigest()[:8]}.wav"


def voices(run=subprocess.run):
    """The voice names `say -v '?'` lists: the text before the language column."""
    output = run(["say", "-v", "?"], capture_output=True, text=True).stdout
    names = set()
    for line in output.splitlines():
        # "Daniel (English (UK)) en_GB    # text" on newer macOS, "Alex   en_US    # text" on older ones: the name ends
        # where the locale code (en_GB) starts, and `say -v Daniel` takes the part before the language in brackets.
        head = re.split(r"\s+[a-z]{2,3}_[A-Za-z0-9]+\s+#", line)[0].strip()
        if head:
            names.add(head)
            names.add(head.split(" (")[0])
    return names


def wav_tasks(tasks):
    return [t for t in tasks if t.get("wav")]


def make_all(tasks, wav_folder, run=subprocess.run):
    """Checks every voice first, then writes one WAV per voice-request test. A missing voice raises VoiceMissing naming it."""
    available = voices(run)
    missing = sorted({t["wav"]["voice"] for t in wav_tasks(tasks)} - available)
    if missing:
        raise VoiceMissing("the voice " + ", ".join(missing) + " is missing; add it under System Settings > Accessibility > Spoken Content")
    os.makedirs(wav_folder, exist_ok=True)
    made = []
    for task in wav_tasks(tasks):
        spec = task["wav"]
        path = os.path.join(wav_folder, wav_name(task["id"], spec["voice"], spec["text"]))
        run(["say", "-v", spec["voice"], "--file-format=WAVE", "--data-format=LEI16@16000", "-o", path, spec["text"]], check=True)
        made.append(path)
    return made


def format_ok(path):
    with wave.open(path, "rb") as handle:
        return handle.getframerate() == 16000 and handle.getsampwidth() == 2 and handle.getnchannels() == 1


def present(tasks, wav_folder):
    return all(os.path.exists(os.path.join(wav_folder, wav_name(t["id"], t["wav"]["voice"], t["wav"]["text"]))) for t in wav_tasks(tasks))
