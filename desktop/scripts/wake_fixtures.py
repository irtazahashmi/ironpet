#!/usr/bin/env python3
"""Makes the WAV fixtures for the wake word measurement (macOS: `say` and `afconvert`). Usage: wake_fixtures.py <output dir>.

Names starting with pos_ say "Hey Ghost"; neg_ clips are speech that must not wake, plus room noise, a hum and clicks."""
import math, os, random, struct, subprocess, sys, wave

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
voices = ["Samantha", "Daniel", "Karen", "Moira", "Rishi", "Fred"]
pos = ["Hey Ghost, what is on my list today?", "Hey Ghost", "Hey Ghost, summarize my unread messages", "Hi Ghost, open my tasks",
       "Hey Ghost, how long is my next meeting", "Hey Ghost remind me to call Sam at three"]
neg = ["I watched a ghost movie last night", "Ghost is a really good name for a cat", "Hey there, how are you doing today",
       "The meeting starts at three, can you join", "Let us go over the quarterly numbers before lunch",
       "Hey Google, what is the weather tomorrow", "Okay so the build failed again on the second step",
       "Did you see the ghost town we drove past", "He said hey to the host at the door",
       "Can you send me that report when you have a minute", "Hey Gus, are you coming to dinner",
       "The coast looks beautiful this time of year", "I think the most important thing is to ship it",
       "Turn the music down a little please"]


def speak(name, text, voice):
    aiff = f"{out}/{name}.aiff"
    subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, f"{out}/{name}.wav"], check=True)
    os.remove(aiff)


for i, text in enumerate(pos):
    for voice in voices:
        speak(f"pos_{i}_{voice}", text, voice)
for i, text in enumerate(neg):
    for voice in voices[:3]:
        speak(f"neg_{i}_{voice}", text, voice)

random.seed(4)


def noise(name, sample, seconds=3):
    with wave.open(f"{out}/{name}.wav", "wb") as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(16000)
        f.writeframes(b"".join(struct.pack("<h", int(max(-32767, min(32767, sample(i))))) for i in range(16000 * seconds)))


noise("neg_noise_room", lambda i: random.gauss(0, 600))
noise("neg_noise_loud", lambda i: random.gauss(0, 3000))
noise("neg_hum", lambda i: 4000 * math.sin(2 * math.pi * 120 * i / 16000) + random.gauss(0, 300))
noise("neg_clicks", lambda i: 20000 if i % 8000 < 40 else random.gauss(0, 200))
