#!/usr/bin/env python3
"""Measures which work blocks the main thread of the ironpet Mac app for 16 ms or more, in five situations.

    buildslot -- ./scripts/bundle.sh                       # builds build/IronPet.app
    python3 scripts/main_thread_bench.py --app build/IronPet.app --scenario all
    python3 scripts/main_thread_bench.py --scenario idle,send --idle-seconds 30
    python3 scripts/main_thread_bench.py --list

Each scenario starts the app with `--test-mode`, a fresh temporary IRONPET_ROOT and IRONPET_MAIN_THREAD_PROBE=<file>, seeds data
(40 automations with history, 30 dashboards, 300 notifications, 300 memory pages, 30 meetings and a thread of 3,000 items), measures
one window and quits the app. The folder is deleted afterwards, also on Ctrl-C. The app's UserDefaults domain is saved and restored,
as power_bench.py does. Run it on a Mac with nothing else running, with the installed IronPet closed or not (the script refuses
to start while another IronPet runs, because the two would share defaults).

The probe (Sources/IronPetKit/Support/MainThreadProbe.swift) writes one JSON line for each pass of the main run loop that took 16 ms
or more, with the database calls that ran on the main thread during it. The table has, per scenario:

  Passes/min    run loop passes of 16 ms or more, per minute of the measured window
  Longest ms    the longest pass
  Blocked ms/min  the summed length of those passes, per minute
  Causes        the three largest. "db" rows are database calls on the main thread, summed by calling function (the probe times them,
                so they are exact). "sample" rows are the heaviest frames of the main thread in `sample <pid> 8`, taken during the
                busiest 8 s of the window. Sample counts are inclusive (a frame counts the time of everything it called, so rows
                overlap) and are in ms at the default 1 ms interval.

Scenarios: idle, send (10 messages through the stub agent), stream (2,000 tokens), open (a 3,000-item thread appears in the chat),
sync (200 changes and the reload a sync push runs), poll (idle with a client that polls GET /v1/automations and
GET /v1/meetings/details every 400 ms, as the Rust desktop app does).
"""
import argparse
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import power_bench as pb  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_APP = os.path.join(REPO, "build", "IronPet.app")
THRESHOLD_MS = 16.0


def free_port():
    """A port nobody listens on, so a host another run keeps on the old fixed port does not make the remote API fail to start."""
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]
SCENARIOS = ["idle", "send", "stream", "open", "sync", "sync-dashboards", "poll"]
DESCRIPTIONS = {
    "idle": "the app idles with the seeded data",
    "send": "10 messages through the stub agent",
    "stream": "a 2,000 token reply streams into the chat",
    "open": "a thread of 3,000 items opens in the chat",
    "sync": "200 changes arrive and the stores reload",
    "sync-dashboards": "a push edits 30 dashboards and their files are written",
    "poll": "idle while a client polls the Mac every 400 ms",
}
SEED = {"notifications": 300, "dashboards": 30, "memory": 300, "meetings": 30}
AUTOMATIONS = 40
THREAD_ITEMS = 3000
SAMPLE_SECONDS = 8

# Frames of these images are the run loop and the kernel, not the app's work.
SYSTEM_IMAGES = {"dyld", "libdispatch.dylib", "CoreFoundation", "HIToolbox", "libsystem_kernel.dylib", "libsystem_pthread.dylib",
                 "libsystem_c.dylib", "libsystem_platform.dylib"}
ENTRY = re.compile(r"^(start|main|NSApplicationMain|_NSApplicationMain|-\[NSApplication[ (]|_DPS|-\[NSRunLoop|\$s.*main$)")
IDLE = re.compile(r"mach_msg|__CFRunLoopServiceMachPort|semaphore_wait|__psynch|_dispatch_semaphore|kevent")


# ---------- reading the probe and `sample` ----------

def read_passes(path, since, until):
    """The probe's JSON lines whose pass started in [since, until] (epoch seconds)."""
    passes = []
    try:
        with open(path) as f:
            for line in f:
                try:
                    p = json.loads(line)
                except ValueError:
                    continue
                if since <= p["start"] <= until:
                    passes.append(p)
    except FileNotFoundError:
        pass
    return passes


def summarize(passes, seconds):
    """Counts and the largest database causes of the passes of one window of `seconds`."""
    minutes = max(seconds, 1e-9) / 60
    long_passes = [p for p in passes if p["milliseconds"] >= THRESHOLD_MS]
    by_function = {}
    for p in long_passes:
        for call in p.get("database", []):
            key = f"{call['kind']} {call.get('function') or 'unknown'}"
            by_function[key] = by_function.get(key, 0.0) + call["milliseconds"]
    return {
        "passes": len(long_passes),
        "passes_per_minute": len(long_passes) / minutes,
        "longest": max((p["milliseconds"] for p in long_passes), default=0.0),
        "blocked_per_minute": sum(p["milliseconds"] for p in long_passes) / minutes,
        "db": sorted(by_function.items(), key=lambda kv: -kv[1]),
    }


SAMPLE_LINE = re.compile(r"^([\s+!:|]*)(\d+)\s+(.+?)(?:\s+\(in ([^)]+)\))?(?:\s+\+\s+[\d,]+)?\s+\[0x[0-9a-f,.]+\]\s*$")


def main_thread_frames(text):
    """From the text `sample` writes: {frame name: inclusive sample count} for the main thread. The run loop, the kernel and a wait
    (`mach_msg`, a semaphore) are left out, with everything below a wait, and so are frames the build has no symbol for (`???`) and
    frames that only pass their whole count to one child. Where a name repeats, the biggest count wins."""
    nodes = []
    inside = False
    for line in text.splitlines():
        if re.match(r"^\s*\d+ Thread_\d+", line):
            inside = "com.apple.main-thread" in line or "Main Thread" in line
            continue
        if line.startswith("Total number in stack") or line.startswith("Sort by top of stack"):
            inside = False
        if not inside:
            continue
        m = SAMPLE_LINE.match(line)
        if m:
            nodes.append({"depth": len(m.group(1)), "count": int(m.group(2)), "name": m.group(3), "image": m.group(4) or "", "kids": []})
    stack = []
    for node in nodes:
        while stack and stack[-1]["depth"] >= node["depth"]:
            stack.pop()
        if stack:
            stack[-1]["kids"].append(node)
        stack.append(node)
    frames = {}

    def walk(node):
        if IDLE.search(node["name"]):
            return
        passes = len(node["kids"]) == 1 and node["kids"][0]["count"] == node["count"]
        if node["image"] not in SYSTEM_IMAGES and not node["name"].startswith("???") and not ENTRY.match(node["name"]) and not passes:
            frames[node["name"]] = max(frames.get(node["name"], 0), node["count"])
        for kid in node["kids"]:
            walk(kid)

    roots = [n for n in nodes if not any(n is k for other in nodes for k in other["kids"])]
    for root in roots:
        walk(root)
    return frames


def top_frames(frames, n=3):
    return sorted(frames.items(), key=lambda kv: -kv[1])[:n]


def causes(summary, sampled, n=3):
    """The three largest causes: database calls (ms, exact) and sample frames (ms, inclusive), by size."""
    rows = [(f"db {name}", ms) for name, ms in summary["db"]] + [(f"sample {name}", float(c)) for name, c in sampled]
    rows.sort(key=lambda r: -r[1])
    return rows[:n]


HEADER = ("| Scenario | Passes over 16 ms per minute | Longest pass ms | Blocked ms per minute | Three largest causes (inclusive, ms) | Notes |\n"
          "|---|---|---|---|---|---|")


def table_row(name, summary, sampled, note=""):
    cause = "<br>".join(f"{label.replace('|', '/')}: {ms:.0f}" for label, ms in causes(summary, sampled)) or "none over 16 ms"
    return (f"| {name} | {summary['passes_per_minute']:.1f} | {summary['longest']:.0f} | {summary['blocked_per_minute']:.0f} "
            f"| {cause} | {note} |")


# ---------- running the app ----------

def same_bundle_running(app):
    """The pid of a running IronPet that has the bundle id of `app`, or None. Two of them share one UserDefaults domain."""
    mine = pb.bundle_id(app)
    for pid in pb.running_ironpet():
        command = subprocess.run(["ps", "-o", "command=", "-p", pid], capture_output=True, text=True).stdout
        m = re.match(r"(.*?\.app)/Contents/MacOS/", command)
        try:
            if m and pb.bundle_id(m.group(1)) == mine:
                return pid
        except (OSError, KeyError, ValueError):
            return pid
    return None



class Run:
    def __init__(self, app, scenario, args):
        self.app, self.scenario, self.args = app, scenario, args
        self.root = tempfile.mkdtemp(prefix="ironpet-mtbench-")
        self.probe = os.path.join(self.root, "probe.jsonl")
        self.proc = None
        self.log = None
        self.threads = []
        self.port = free_port()
        self.statuses = {}
        self.detail_meetings = 0

    def call(self, method, path, body=None, timeout=120):
        port = open(os.path.join(self.root, "port")).read().strip()
        token = open(os.path.join(self.root, "token")).read().strip()
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, method=method,
                                     headers={"X-Ironpet-Token": token, "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
        return json.loads(raw) if raw else {}

    def remote(self, method, path, body=None, token=None, headers=None, timeout=20):
        h = {"Content-Type": "application/json", **(headers or {})}
        if token:
            h["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", data=json.dumps(body).encode() if body is not None else None,
                                     method=method, headers=h)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b"{}")

    def start(self):
        config = {"remote": {"enabled": True, "port": self.port, "address": "https://mac.example.ts.net"}}
        with open(os.path.join(self.root, "config.json"), "w") as f:
            json.dump(config, f)
        env = {**os.environ, "IRONPET_ROOT": self.root, "IRONPET_MAIN_THREAD_PROBE": self.probe}
        fresh = ["-chatAttachments", "()", "-chatDraft", "", "-chatThread", ""]
        self.log = open(os.path.join(self.root, "app.log"), "w")
        self.proc = subprocess.Popen([os.path.join(self.app, "Contents", "MacOS", "IronPet"), "--test-mode", *fresh], env=env,
                                     stdout=self.log, stderr=subprocess.STDOUT, start_new_session=True)
        if not pb.wait_for(lambda: os.path.exists(os.path.join(self.root, "port")) or self.proc.poll() is not None, 40):
            raise RuntimeError("the app did not write its port file within 40 s")
        if self.proc.poll() is not None:
            raise RuntimeError(f"the app exited with code {self.proc.returncode}")
        pb.wait_for(lambda: os.path.exists(os.path.join(self.root, "token")), 10)
        time.sleep(3)

    def seed(self, with_thread):
        pb.seed_history(self.root, AUTOMATIONS)
        # Chat first: the stub answers and starts no agent.
        self.call("POST", "/test/chat/stub", {"answer": "stub answer"})
        body = dict(SEED)
        if with_thread:
            body["thread"] = THREAD_ITEMS
        answer = self.call("POST", "/test/bench/seed", body, timeout=600)
        if not answer.get("ok"):
            raise RuntimeError(f"seeding failed: {answer}")
        self.seeded = answer

    def pair(self):
        """Pairs a fake client as the Rust desktop app does on the same Mac, and returns its token. The desktop app sends
        `device_kind: "windows"` and pairs over the loopback listener, which is what `RemoteDesktopHost.isLocalDesktop` checks. Without
        the kind, `/v1/meetings/details` answers 403 and the poll scenario measures nothing."""
        code = self.call("POST", "/test/remote/code")
        status, pair = self.remote("POST", "/v1/pair", {"code": code["code"], "device_name": "Bench client", "device_kind": "windows"})
        if status != 202:
            raise RuntimeError(f"pairing answered {status}")
        self.call("POST", "/test/automations/bubble", {"id": f"remote-pairing:{pair['pairing_id']}", "button": "Allow"})
        status, poll = self.remote("GET", f"/v1/pair/{pair['pairing_id']}", headers={"X-Pairing-Secret": pair["secret"]})
        if not poll.get("token"):
            raise RuntimeError(f"pairing gave no token: {poll}")
        return poll["token"]

    def sample(self):
        """Runs `sample` in the background. Returns the output path."""
        out = os.path.join(self.root, "sample.txt")
        t = threading.Thread(target=lambda: subprocess.run(["sample", str(self.proc.pid), str(self.args.sample_seconds), "-file", out],
                                                          capture_output=True), daemon=True)
        t.start()
        self.threads.append(t)
        return out

    def stop(self):
        pb.stop_app(self.proc)
        if self.log:
            self.log.close()
        shutil.rmtree(self.root, ignore_errors=True)


def drive(run, name):
    """Runs the actions of a scenario and returns its measured length in seconds. The sample runs during the first seconds."""
    if name in ("idle", "poll"):
        stop = threading.Event()
        if name == "poll":
            token = run.pair()

            def poll():
                while not stop.wait(0.4):
                    for path in ("/v1/automations", "/v1/meetings/details"):
                        try:
                            code, body = run.remote("GET", path, token=token, timeout=10)
                        except OSError:
                            continue
                        run.statuses[f"{path} {code}"] = run.statuses.get(f"{path} {code}", 0) + 1
                        if path.endswith("details") and code == 200:
                            run.detail_meetings = len(body.get("meetings", []))
            t = threading.Thread(target=poll, daemon=True)
            t.start()
        run.sample()
        time.sleep(run.args.idle_seconds)
        stop.set()
    elif name == "send":
        run.sample()
        for i in range(10):
            run.call("POST", "/test/chat", {"prompt": f"Message {i}: please summarize the loader.", "newChat": False})
            time.sleep(1.5)
        time.sleep(3)
    elif name == "stream":
        run.sample()
        run.call("POST", "/test/stream-reply", {"tokens": 2000, "paragraphWords": 40, "intervalMs": 5})
        time.sleep(20)
    elif name == "open":
        run.sample()
        run.call("POST", "/test/bench/seed", {"thread": THREAD_ITEMS}, timeout=300)
        time.sleep(12)
    elif name == "sync":
        run.sample()
        run.call("POST", "/test/bench/sync", {"changes": 200}, timeout=300)
        time.sleep(12)
    elif name == "sync-dashboards":
        run.sample()
        run.call("POST", "/test/bench/sync-dashboards", {"dashboards": 30}, timeout=300)
        time.sleep(12)


def run_scenario(name, args):
    domain = pb.bundle_id(args.app)
    defaults = pb.Defaults(domain)
    defaults.save()
    run = Run(args.app, name, args)
    try:
        run.start()
        run.seed(with_thread=name != "open")
        # Let the seeding settle, so the window holds only the scenario.
        time.sleep(args.settle)
        if name == "stream" and args.scroll_first:
            # A reader who scrolled through the whole thread before the reply starts. Not counted in the window.
            for step in range(0, 11):
                run.call("POST", "/test/scroll", {"fraction": step / 10})
                time.sleep(0.4)
            time.sleep(2)
        started = time.time()
        with pb.LoadWatch() as load:
            drive(run, name)
        ended = time.time()
        for t in run.threads:
            t.join(args.sample_seconds + 20)
        if run.proc.poll() is not None:
            raise RuntimeError(f"the app exited with code {run.proc.returncode} during the scenario")
        seconds = ended - started
        summary = summarize(read_passes(run.probe, started, ended), seconds)
        sample_path = os.path.join(run.root, "sample.txt")
        sampled = []
        if os.path.exists(sample_path):
            sampled = top_frames(main_thread_frames(open(sample_path).read()))
        if args.keep_samples:
            for src, dst in ((sample_path, f"sample-{name}.txt"), (run.probe, f"probe-{name}.jsonl")):
                if os.path.exists(src):
                    shutil.copy(src, os.path.join(args.keep_samples, dst))
        note = f"{seconds:.0f} s window"
        if name == "poll":
            note += "; " + ", ".join(f"{k} x{v}" for k, v in sorted(run.statuses.items())) + f"; {run.detail_meetings} meetings in the details reply"
            details = {k: v for k, v in run.statuses.items() if k.startswith("/v1/meetings/details")}
            if not details or any(not k.endswith(" 200") for k in details):
                raise RuntimeError(f"the poll client did not get 200 from /v1/meetings/details: {run.statuses}")
        if load.peak > args.max_load:
            note += f"; noisy: load rose to {load.peak:.1f}"
        return table_row(name, summary, sampled, note), {"scenario": name, "seconds": seconds, **summary, "sample": sampled}
    finally:
        run.stop()
        defaults.restore()


def main():
    parser = argparse.ArgumentParser(description="Main-thread blockers of the ironpet Mac app in five situations.")
    parser.add_argument("--app", default=DEFAULT_APP, help="the release .app to measure (default build/IronPet.app)")
    parser.add_argument("--scenario", default="all", help="a comma-separated list of scenarios, or 'all'")
    parser.add_argument("--idle-seconds", type=int, default=60, help="length of the idle and poll windows")
    parser.add_argument("--settle", type=int, default=10, help="seconds to wait between seeding and measuring")
    parser.add_argument("--max-load", type=float, default=4.0, help="mark a run noisy when the load average rises above this")
    parser.add_argument("--json", help="also write the numbers to this file")
    parser.add_argument("--sample-seconds", type=int, default=SAMPLE_SECONDS,
                        help="how long `sample` watches the main thread, from the start of the scenario (default %(default)s)")
    parser.add_argument("--scroll-first", action="store_true",
                        help="stream scenario: scroll through the whole thread (top to end) before the reply starts")
    parser.add_argument("--keep-samples", help="a folder to copy each scenario's `sample` output and probe file into")
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    if args.list:
        for n in SCENARIOS:
            print(f"{n}: {DESCRIPTIONS[n]}")
        return 0
    names = SCENARIOS if args.scenario == "all" else args.scenario.split(",")
    unknown = [n for n in names if n not in SCENARIOS]
    if unknown:
        print(f"main_thread_bench: unknown scenario {unknown[0]}. Scenarios: {', '.join(SCENARIOS)}", file=sys.stderr)
        return 2
    exe = os.path.join(args.app, "Contents", "MacOS", "IronPet")
    if not os.path.exists(exe):
        print(f"main_thread_bench: {exe} is missing. Build it with: buildslot -- ./scripts/bundle.sh", file=sys.stderr)
        return 2
    clash = same_bundle_running(args.app)
    if clash:
        print(f"main_thread_bench: IronPet with the same bundle id already runs (pid {clash}). Quit it first, so the two do not "
              "share defaults. A copy with another bundle id (IRONPET_BUNDLE_ID in scripts/bundle.sh) may run beside it.", file=sys.stderr)
        return 2
    if args.keep_samples:
        os.makedirs(args.keep_samples, exist_ok=True)

    def on_sigterm(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, on_sigterm)
    print(HEADER, flush=True)
    results, status = [], 0
    try:
        for n in names:
            print(f"[{n}] {DESCRIPTIONS[n]}", file=sys.stderr, flush=True)
            try:
                row, data = run_scenario(n, args)
                print(row, flush=True)
                results.append(data)
            except (RuntimeError, OSError, urllib.error.URLError, ValueError, KeyError) as e:
                print(f"| {n} | | | | | failed: {e} |", flush=True)
                status = 1
            time.sleep(3)
    except KeyboardInterrupt:
        print("main_thread_bench: interrupted", file=sys.stderr)
        return 130
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=2)
    return status


if __name__ == "__main__":
    sys.exit(main())
