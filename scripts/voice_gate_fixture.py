#!/usr/bin/env python3
"""Writes Tests/IronPetCoreTests/Fixtures/voice-gate-parity.json: for each sentence below, the token ids the Python `tokenizers`
library produces from Resources/voice-gate/tokenizer.json (cut to 64 tokens) and the Core ML model's probabilities. The Swift
tokenizer and the Mac app's classifier tests compare against it. The sentences are written for this file, not taken from
real transcripts.

Run (same environment as voice_gate_coreml.py):
  python scripts/voice_gate_fixture.py Resources/voice-gate Tests/IronPetCoreTests/Fixtures/voice-gate-parity.json
"""
import json, os, sys
import numpy as np

MAXLEN = 64
LABELS = ["command", "question", "noise"]

SENTENCES = [
    "stop reading", "wait", "open Safari and search for a recipe", "what is on my calendar tomorrow",
    "can you check if the build passed", "the weather is nice today", "um", "uh, um.", "hmm", "",
    "Okay, so let's see if the microphone works now.", "please summarise the last three messages",
    "what changed in the last hour?", "no no no, not that one", "the the microphone", "I think we should go for lunch",
    "send this to Nora", "how many unread mails do I have", "that is a good point", "cancel the reminder",
    "Hallo, kannst du bitte die letzte Nachricht vorlesen?", "warte kurz", "ähm, was steht heute im Kalender",
    "Wie spät ist es in Tokio?", "Das Wetter ist heute wirklich schön.", "öffne den Ordner mit den Rechnungen",
    "otvori kalendar i pokaži sutrašnje sastanke", "koje otvorene liste imam", "ovo je baš lijep dan",
    "stani, nemoj to da čitaš", "отвори календар и покажи сутрашње састанке", "који су ми непрочитани мејлови",
    "Привет, как дела сегодня?", "останови чтение, пожалуйста", "Dziękuję, to wszystko na dziś.",
    "peux-tu lire le dernier message à voix haute ?", "euh, je ne sais pas trop", "¿qué hay en mi calendario mañana?",
    "apri il browser e cerca una ricetta", "ik denk dat het morgen gaat regenen",
    "7", "42 plus 17", "call 555 0134 at 9:30", "😀", "ok 👍 thanks", "ǅ ﬁne ① Ａ１ ½ café",
    "   leading and   repeated   spaces  ", "tabs\tand\nnewlines in one sentence",
    "this sentence has a zzzqxjv wxyzk in it", "日本語のテキストも少し", "emoji 🎉🎉🎉 and more 🎉 text",
    "Is it going to rain this afternoon or should I take the bike to work instead of the car",
    " ".join(["please remind me to water the plants when I am back from the office today"] * 8),
    " ".join(["word%d" % i for i in range(100)]),
    "a " * 100, "stop " * 70 + "now",
    "Well, I was just thinking about whether we could maybe move the meeting to Thursday.",
    "thank you", "you", "mhm", "yeah",
]


def main():
    folder, out = sys.argv[1], sys.argv[2]
    import coremltools as ct
    from tokenizers import Tokenizer
    tok = Tokenizer.from_file(os.path.join(folder, "tokenizer.json"))
    tok.no_padding()
    ml = ct.models.MLModel(os.path.join(folder, "VoiceGate.mlpackage"), compute_units=ct.ComputeUnit.CPU_ONLY)
    rows = []
    for text in SENTENCES:
        ids = tok.encode(text).ids[:MAXLEN]
        n = len(ids)
        feed = {"input_ids": np.array([ids + [1] * (MAXLEN - n)], np.int32),
                "attention_mask": np.array([[1] * n + [0] * (MAXLEN - n)], np.int32)}
        probs = [round(float(p), 5) for p in ml.predict(feed)["probs"][0]]
        rows.append({"text": text, "ids": ids, "probs": probs, "label": LABELS[int(np.argmax(probs))],
                     "stops": bool(max(probs) >= 0.89 and int(np.argmax(probs)) < 2)})
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w") as f:
        json.dump(rows, f, ensure_ascii=False, indent=0)
    print("wrote", len(rows), "sentences to", out)


if __name__ == "__main__":
    main()
