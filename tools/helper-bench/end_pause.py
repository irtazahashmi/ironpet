#!/usr/bin/env python3
"""The end pause measurement (#1114, S15). Standard library only.

It feeds clips of English and German speech through the app's real sentence-end rule (`DesktopFollowUpListener`) and the real Parakeet
transcriber, once per end pause value from 0.3 to 1.5 s, through the bench app's `POST /test/desktop/end-pause` route. No model call is
made and nothing is spent. Per language and kind it reports how often one request was cut into two or more sentences, and the median and
90th percentile time from the last voiced sample to the hand-over of the last sentence.

  end_pause.py --make-corpus   the `say` clips and, from the downloaded FLEURS test sets, the read speech clips
  end_pause.py --run           feeds them and prints the table; writes raw.json and table.json next to the clips
  end_pause.py --table raw.json   prints the table of an earlier run

The clips live outside the repo, in ~/.local/share/ironpet-bench/end-pause/. Only this script and end_pause_sentences.json are committed.
Read speech: Google FLEURS test split, en_us and de_de, licence CC-BY-4.0 (https://huggingface.co/datasets/google/fleurs).
"""
import json
import math
import os
import re
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser("~")
DATA = os.environ.get("BENCH_DATA", os.path.join(HOME, ".local/share/ironpet-bench"))
ROOT = os.path.join(DATA, "end-pause")
PAUSES = [round(0.3 + 0.1 * step, 1) for step in range(13)]  # 0.3 to 1.5
LANGS = ("en", "de")
KINDS = ("short", "hesitation", "read")
SPLIT_LIMIT = 0.05
FALLBACK_CAP = 1.2
COMPLETE_SAVING_MS = 150


# --- the pure parts: tested in test_bench.py ---

def percentile(values, share):
    """The nearest-rank percentile (share 0.5 is the median), or None for no values."""
    if not values:
        return None
    ordered = sorted(values)
    rank = max(1, math.ceil(share * len(ordered)))
    return ordered[rank - 1]


def clip_outcome(clip, run):
    """(split, latency, complete) of one clip at one pause. split: two or more sentences. latency: seconds from the last voiced sample to the
    hand-over of the last sentence (None when no sentence came). complete: the last sentence ends in . ? or !."""
    sentences = run.get("sentences", [])
    if not sentences:
        return False, None, False
    last = sentences[-1]
    return len(sentences) >= 2, round(last["at"] - clip["lastVoiced"], 3), bool(re.search(r"[.?!][\"')\]]*\s*$", last["text"].strip()))


def aggregate(clips):
    """Rows of the table: one per language, kind and pause, over the clips of that language and kind. `clips` is the raw result with `lang` and
    `kind` added to each clip."""
    cells = {}
    for clip in clips:
        for run in clip["runs"]:
            cells.setdefault((clip["lang"], clip["kind"], run["pause"]), []).append(clip_outcome(clip, run))
    rows = []
    for (lang, kind, pause), outcomes in sorted(cells.items()):
        latencies = [latency for _, latency, _ in outcomes if latency is not None]
        rows.append({"lang": lang, "kind": kind, "pause": pause, "clips": len(outcomes), "split_rate": sum(1 for s, _, _ in outcomes if s) / len(outcomes),
                     "none": sum(1 for _, latency, _ in outcomes if latency is None),
                     "median_s": percentile(latencies, 0.5), "p90_s": percentile(latencies, 0.9)})
    return rows


def split_rate(rows, lang, kind, pause):
    for row in rows:
        if (row["lang"], row["kind"], row["pause"]) == (lang, kind, pause):
            return row["split_rate"]
    return None


def pick_default(rows, pauses=PAUSES):
    """The default end pause. The shortest value whose split rate on the hesitation requests is at most 5 % in both languages, rounded up to
    0.1 s. When none in range qualifies, the value with the lowest hesitation split rate (the mean of both languages) under 1.2 s, the shorter
    one on a tie. Returns (pause, rule)."""
    for pause in pauses:
        rates = [split_rate(rows, lang, "hesitation", pause) for lang in LANGS]
        if all(rate is not None and rate <= SPLIT_LIMIT for rate in rates):
            return round(math.ceil(pause * 10 - 1e-9) / 10, 1), "shortest pause with a hesitation split rate of at most 5 % in both languages"
    best = None
    for pause in pauses:
        if pause >= FALLBACK_CAP:
            continue
        rates = [split_rate(rows, lang, "hesitation", pause) for lang in LANGS]
        if any(rate is None for rate in rates):
            continue
        score = sum(rates) / len(rates)
        if best is None or score < best[0] - 1e-12:
            best = (score, pause)
    return (round(best[1], 1) if best else None), "no value up to 1.5 s meets 5 % in both languages; lowest split rate under 1.2 s"


def complete_sentence_gain(clips, default, candidates=None):
    """Whether a shorter pause for sentences that already end in . ? ! would pay. For each candidate pause below the default: over the clips
    whose first sentence at that pause ends in . ? !, the share that went on to a second sentence (the rule would have cut them), and the
    median time saved against the default, over the hesitation and short clips. Returns a list of dicts; `qualifies` is True when the split
    rate is at most 5 % and the median saving is at least 150 ms."""
    candidates = candidates or [p for p in PAUSES if p < default]
    out = []
    for pause in candidates:
        splits = []
        saved = []
        for clip in clips:
            if clip["kind"] == "read":
                continue
            by_pause = {run["pause"]: run for run in clip["runs"]}
            if pause not in by_pause or default not in by_pause:
                continue
            first = by_pause[pause]["sentences"][:1]
            if not first or not re.search(r"[.?!][\"')\]]*\s*$", first[0]["text"].strip()):
                continue
            splits.append(len(by_pause[pause]["sentences"]) >= 2)
            _, fast, _ = clip_outcome(clip, by_pause[pause])
            _, slow, _ = clip_outcome(clip, by_pause[default])
            if fast is not None and slow is not None and not splits[-1]:
                saved.append((slow - fast) * 1000)
        rate = sum(splits) / len(splits) if splits else None
        median = percentile(saved, 0.5)
        out.append({"pause": pause, "clips": len(splits), "split_rate": rate, "median_saved_ms": median,
                    "qualifies": rate is not None and rate <= SPLIT_LIMIT and median is not None and median >= COMPLETE_SAVING_MS})
    return out


def format_table(rows):
    lines = ["| language | kind | pause (s) | clips | split | median (s) | p90 (s) | no sentence |", "|---|---|---|---|---|---|---|---|"]
    for row in rows:
        median = "-" if row["median_s"] is None else "%.2f" % row["median_s"]
        p90 = "-" if row["p90_s"] is None else "%.2f" % row["p90_s"]
        lines.append("| %s | %s | %.1f | %d | %.1f %% | %s | %s | %d |" % (row["lang"], row["kind"], row["pause"], row["clips"], row["split_rate"] * 100, median, p90, row["none"]))
    return "\n".join(lines)


# --- the machine parts ---

def say(voice, text, out):
    subprocess.run(["say", "-v", voice, "-o", out, "--file-format=WAVE", "--data-format=LEI16@16000", text], check=True)


def make_say_clips(manifest):
    spec = json.load(open(os.path.join(HERE, "end_pause_sentences.json")))
    for lang in LANGS:
        for voice in spec["voices"][lang]:
            tag = re.sub(r"\W+", "", voice.split(" (")[0])
            for kind in ("short", "hesitation"):
                for number, text in enumerate(spec[kind][lang]):
                    if kind == "short":
                        variants = [(None, text)]
                    else:
                        before, after = text.split("|")
                        variants = [(gap, "%s [[slnc %d]] %s" % (before, round(gap * 1000), after)) for gap in spec["gaps"]]
                    for gap, spoken in variants:
                        ident = "%s-%s-%s-%02d%s" % (lang, kind, tag, number, "" if gap is None else "-g%d" % round(gap * 1000))
                        path = os.path.join(ROOT, "clips", ident + ".wav")
                        os.makedirs(os.path.dirname(path), exist_ok=True)
                        if not os.path.exists(path):
                            say(voice, spoken, path)
                        manifest.append({"id": ident, "path": path, "lang": lang, "kind": kind, "text": spoken.replace("[[slnc ", "[pause ").replace("]]", "]"), "gap": gap})


def make_read_clips(manifest, per_language=120):
    import tarfile
    import wave
    for lang, archive in (("en", "en.tar.gz"), ("de", "de.tar.gz")):
        source = os.path.join(ROOT, "dl", archive)
        if not os.path.exists(source):
            print("missing %s: download the FLEURS test split first (see the docstring)" % source)
            continue
        taken = 0
        with tarfile.open(source, "r:gz") as tar:
            for member in tar:
                if not member.name.endswith(".wav"):
                    continue
                path = os.path.join(ROOT, "clips", "%s-read-%s" % (lang, os.path.basename(member.name)))
                if not os.path.exists(path):
                    os.makedirs(os.path.dirname(path), exist_ok=True)
                    raw = path + ".src"
                    with open(raw, "wb") as handle:
                        handle.write(tar.extractfile(member).read())
                    # FLEURS stores 32-bit float; the bench feeds 16 kHz 16-bit mono.
                    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", raw, path], check=True)
                    os.remove(raw)
                try:
                    with wave.open(path) as clip:
                        seconds = clip.getnframes() / clip.getframerate()
                        ok = clip.getframerate() == 16000 and clip.getnchannels() == 1 and clip.getsampwidth() == 2
                except wave.Error:
                    ok = False
                if not ok or not 3 <= seconds <= 15:
                    os.remove(path)
                    continue
                manifest.append({"id": os.path.basename(path)[:-4], "path": path, "lang": lang, "kind": "read", "text": "", "gap": None})
                taken += 1
                if taken >= per_language:
                    break
        print("%s: %d read clips" % (lang, taken))


def call(method, path, body=None):
    port = open(os.path.join(DATA, "root", "port")).read().strip()
    token = open(os.path.join(DATA, "root", "token")).read().strip()
    request = urllib.request.Request("http://127.0.0.1:%s%s" % (port, path), method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"X-Ironpet-Token": token, "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as reply:
        return json.loads(reply.read())


def run_measurement(manifest, raw_path):
    out = os.path.join(ROOT, "raw.jsonl")
    reply = call("POST", "/test/desktop/end-pause", {"clips": [{"id": c["id"], "path": c["path"]} for c in manifest], "pauses": PAUSES, "out": out})
    if not reply.get("ok"):
        sys.exit("the bench app refused: %s" % reply)
    while True:
        time.sleep(10)
        progress = call("GET", "/test/desktop/end-pause")
        print("%s %s/%s" % (progress.get("state"), progress.get("done"), progress.get("total")), flush=True)
        if progress.get("state") in ("done", "failed"):
            break
    by_id = {c["id"]: c for c in manifest}
    clips = []
    for line in open(out):
        clip = json.loads(line)
        meta = by_id[clip["id"]]
        clip.update(lang=meta["lang"], kind=meta["kind"], text=meta["text"], gap=meta["gap"])
        clips.append(clip)
    json.dump(clips, open(raw_path, "w"))
    return clips


def report(clips, table_path=None):
    rows = aggregate(clips)
    default, rule = pick_default(rows)
    print(format_table(rows))
    print("\nDefault end pause: %s s (%s)" % (default, rule))
    gain = complete_sentence_gain(clips, default) if default else []
    for item in gain:
        print("  complete sentence at %.1f s: split %s, median saving %s ms, qualifies %s" % (
            item["pause"], "-" if item["split_rate"] is None else "%.1f %%" % (item["split_rate"] * 100),
            "-" if item["median_saved_ms"] is None else "%.0f" % item["median_saved_ms"], item["qualifies"]))
    if table_path:
        json.dump({"rows": rows, "default": default, "rule": rule, "complete_sentence": gain}, open(table_path, "w"), indent=1)


def main(argv):
    manifest_path = os.path.join(ROOT, "manifest.json")
    if "--make-corpus" in argv:
        manifest = []
        make_say_clips(manifest)
        make_read_clips(manifest)
        json.dump(manifest, open(manifest_path, "w"), indent=1)
        print("%d clips in %s" % (len(manifest), manifest_path))
    elif "--run" in argv:
        manifest = json.load(open(manifest_path))
        clips = run_measurement(manifest, os.path.join(ROOT, "raw.json"))
        report(clips, os.path.join(ROOT, "table.json"))
    elif "--table" in argv:
        report(json.load(open(argv[argv.index("--table") + 1])))
    else:
        print(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
