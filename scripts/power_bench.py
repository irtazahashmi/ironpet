#!/usr/bin/env python3
"""Measures a release build of ironpet while it idles: CPU, wakeups, energy impact and sleep assertions.

Run it on a Mac with no battery or with the charger in, and leave the Mac alone while it samples.

    buildslot -- ./scripts/bundle.sh                        # builds build/IronPet.app
    python3 scripts/power_bench.py --profile idle-default --minutes 10
    python3 scripts/power_bench.py --profile all --minutes 10   # every profile, as a Markdown table
    python3 scripts/power_bench.py --list

    # A before and after pair in one window: every profile runs on both builds, alternating which goes first.
    python3 scripts/power_bench.py --profile idle-default,idle-all-on,automations-40 --minutes 10 \\
        --app /path/main/build/IronPet.app --label main --compare-app /path/fixed/build/IronPet.app --compare-label fixed

A profile is a JSON file in scripts/power_bench/. Its `config` becomes the config.json of a fresh temporary
IRONPET_ROOT, and `automations` says whether to seed the built-in GitHub alerts and how many automations get a run.
The script starts the app with that root (so onboarding is skipped, config.json exists), waits `--settle` seconds,
samples with `top -l`, reads `ps -o cputime` and `pmset -g assertions`, quits the app and deletes the folder, also on
Ctrl-C. No root and no powermetrics.

Columns: average and peak CPU as % of one core, idle wakeups per second (the rise of top's running total over the sampling time, plus the largest one-second step), average `top` power (energy impact), CPU seconds
used while sampling, and the sleep assertions the app held. The load column is the one-minute load average at the start and end of sampling, because other work on the Mac
changes the numbers. The notes column reports what could not be measured, for
example a wake word that could not open the microphone, which an unattended run cannot allow. Screen Recording and
Accessibility grants leave no log line, so check them in System Settings before reading the capture and desktop rows.

The app writes UserDefaults (dev.ironpet.app unless the build has its own bundle id, see IRONPET_BUNDLE_ID in
scripts/bundle.sh). The script saves that domain before the run and puts it back afterwards. It refuses to start while
another IronPet runs.
"""
import argparse
import glob
import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import urllib.error
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROFILES = os.path.join(REPO, "scripts", "power_bench")
DEFAULT_APP = os.path.join(REPO, "build", "IronPet.app")
GITHUB_ALERTS = os.path.join(REPO, "Sources", "IronPetCore", "Automations", "AutomationDefaults.swift")

# The wake word logs its status to the unified log (category wake-word, public). The app writes nothing about Screen Recording
# or Accessibility there, so the script cannot tell a missing grant from a quiet feature and the docs say so.
WAKE_WORD_PREDICATE = 'subsystem == "com.ironpet" AND category == "wake-word" AND eventMessage CONTAINS "status unavailable"'


def profile_names():
    return sorted(os.path.splitext(os.path.basename(p))[0] for p in glob.glob(os.path.join(PROFILES, "*.json")))


def load_profile(name):
    with open(os.path.join(PROFILES, f"{name}.json")) as f:
        return json.load(f)


def github_alerts_script():
    """The text of AutomationDefaults.githubScript, so the bench runs what ships."""
    source = open(GITHUB_ALERTS).read()
    match = re.search(r'githubScript = #"""\n(.*?)\n( *)"""#', source, re.S)
    if not match:
        raise SystemExit("power_bench: could not find githubScript in AutomationDefaults.swift")
    return textwrap.dedent(match.group(1) + "\n").rstrip("\n").replace("\n" + match.group(2), "\n")


def write_root(root, profile):
    """Writes config.json, and automations.json when the profile has the built-in alerts. Returns the config path."""
    config_path = os.path.join(root, "config.json")
    with open(config_path, "w") as f:
        json.dump(profile["config"], f, indent=2)
    if profile["automations"].get("builtIn"):
        alerts = {"id": "github-alerts", "name": "GitHub PR and CI alerts", "enabled": True,
                  "trigger": {"type": "script", "minutes": 2, "script": github_alerts_script()},
                  "action": {"type": "none"}, "createdBy": "user"}
        with open(os.path.join(root, "automations.json"), "w") as f:
            json.dump({"automations": [alerts]}, f, indent=2)
    return config_path


def bundle_id(app):
    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
        return plistlib.load(f)["CFBundleIdentifier"]


def running_ironpet():
    return subprocess.run(["pgrep", "-x", "IronPet"], capture_output=True, text=True).stdout.split()


class Defaults:
    """Saves the app's UserDefaults domain and restores it, because the app writes it whatever IRONPET_ROOT says."""

    def __init__(self, domain):
        self.domain = domain
        self.saved = None

    def save(self):
        out = subprocess.run(["defaults", "export", self.domain, "-"], capture_output=True)
        self.saved = out.stdout if out.returncode == 0 and out.stdout.strip() else None

    def restore(self):
        subprocess.run(["defaults", "delete", self.domain], capture_output=True)
        if self.saved:
            subprocess.run(["defaults", "import", self.domain, "-"], input=self.saved, capture_output=True)


def api(root, op, args, timeout=20):
    port = open(os.path.join(root, "port")).read().strip()
    token = open(os.path.join(root, "token")).read().strip()
    body = json.dumps({"op": op, "args": args}).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{port}/automations", data=body, method="POST",
                                 headers={"X-Ironpet-Token": token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        answer = json.loads(r.read())
    if not answer.get("ok"):
        raise RuntimeError(f"automations {op}: {answer.get('error')}")
    return answer.get("result")


def wait_for(predicate, timeout, interval=0.5):
    deadline = time.time() + timeout
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval)
    return None


def seed_history(root, count):
    """Creates `count` automations through the app's own API and runs each once, so each has a history row."""
    for i in range(count):
        n = f"{i + 1:02d}"
        api(root, "create", {"id": f"bench-{n}", "name": f"Bench {n}",
                             "trigger": {"type": "interval", "minutes": 525600, "clock": "wall"},
                             "action": {"type": "bubble", "title": f"Bench {n}", "body": "power bench"}})
    for i in range(count):
        api(root, "run_now", {"id": f"bench-{i + 1:02d}"})
    time.sleep(2)
    done = sum(1 for i in range(count) if api(root, "history", {"id": f"bench-{i + 1:02d}", "limit": 1}))
    if done != count:
        raise RuntimeError(f"only {done} of {count} automations have run history")


def cpu_seconds(pid):
    """`ps -o cputime` prints [[H:]M:]SS.cc."""
    out = subprocess.run(["ps", "-o", "cputime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    if not out:
        return None
    seconds = 0.0
    for part in out.split(":"):
        seconds = seconds * 60 + float(part)
    return seconds


def assertions(pid):
    """The assertions owned by pid, as 'Type "name"' strings."""
    out = subprocess.run(["pmset", "-g", "assertions"], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines():
        if re.search(rf"\bpid {pid}\(", line):
            kind = re.search(r"\]\s+(?:[\d:]+\s+)?(\w+)\s+named:\s+\"(.*)\"", line)
            if kind:
                found.append(f'{kind.group(1)} "{kind.group(2)}"')
    return found


TOP_TIME = re.compile(r"^\d{4}/\d\d/\d\d (\d\d):(\d\d):(\d\d)$")
SUFFIX = {"K": 1e3, "M": 1e6, "B": 1e9}


def top_number(text):
    """`top` marks a value that rose since the last sample with a trailing + (and one that fell with -), and may abbreviate big
    ones with K, M or B."""
    text = text.rstrip("+-")
    if text and text[-1] in SUFFIX:
        return float(text[:-1]) * SUFFIX[text[-1]]
    return float(text)


def parse_top(lines, pid):
    """Turns `top -l N -pid P -stats pid,cpu,idlew,power` output into [(seconds, cpu, idlew_total, power)], one per sample.
    IDLEW is a running total of idle wakeups since the process started, not a rate, so callers must difference it. The
    seconds come from the timestamp line top prints before each sample, because a sample under load can take more than 1 s."""
    samples = []
    now = None
    for line in lines:
        line = line.strip()
        m = TOP_TIME.match(line)
        if m:
            h, mi, sec = (int(g) for g in m.groups())
            now = h * 3600 + mi * 60 + sec
            continue
        parts = line.split()
        if now is not None and len(parts) == 4 and parts[0] == str(pid):
            try:
                samples.append((now, top_number(parts[1]), top_number(parts[2]), top_number(parts[3])))
            except ValueError:
                continue
    # The clock wraps at midnight.
    for i in range(1, len(samples)):
        if samples[i][0] < samples[i - 1][0]:
            samples[i:] = [(t + 86400, *rest) for t, *rest in samples[i:]]
    return samples


def summarize_top(samples):
    """CPU and power are rates top measured over each interval, and the first sample covers the time since launch, so it is
    dropped. Wakeups per second are the rise of the running total over the elapsed time."""
    if len(samples) < 3:
        return None
    body = samples[1:]
    elapsed = samples[-1][0] - samples[0][0]
    steps = [(b[2] - a[2]) / max(1, b[0] - a[0]) for a, b in zip(samples, samples[1:])]
    return {
        "avg_cpu": sum(r[1] for r in body) / len(body),
        "peak_cpu": max(r[1] for r in body),
        "wakeups": (samples[-1][2] - samples[0][2]) / max(1, elapsed),
        "peak_wakeups": max(steps),
        "power": sum(r[3] for r in body) / len(body),
        "samples": len(body),
    }


class LoadWatch:
    """Reads the one-minute load average every few seconds and keeps the highest, so a run that other work disturbed is marked."""

    def __init__(self, interval=5.0):
        self.peak = os.getloadavg()[0]
        self.first = self.peak
        self.last = self.peak
        self._stop = threading.Event()
        self._interval = interval
        self._thread = threading.Thread(target=self._run, daemon=True)

    def _run(self):
        while not self._stop.wait(self._interval):
            self.last = os.getloadavg()[0]
            self.peak = max(self.peak, self.last)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *_):
        self._stop.set()
        self._thread.join(2)
        self.last = os.getloadavg()[0]
        self.peak = max(self.peak, self.last)


def sample_top(pid, seconds, proc_holder):
    """Runs top for `seconds` one-second intervals (one more sample than that, for the baseline) and returns parse_top's list."""
    cmd = ["top", "-l", str(seconds + 1), "-s", "1", "-pid", str(pid), "-stats", "pid,cpu,idlew,power"]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    proc_holder.append(proc)
    lines = list(proc.stdout)
    proc.wait()
    return parse_top(lines, pid)


def stop_app(proc):
    if proc is None or proc.poll() is not None:
        return
    # The app runs in its own session, so signal the group to take its adapter processes too.
    try:
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(10)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
    except ProcessLookupError:
        pass


def notes_from_log(started_at):
    """Reads the unified log since `started_at` (epoch seconds) for a wake word that could not start."""
    since = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(started_at))
    out = subprocess.run(["log", "show", "--info", "--start", since, "--predicate", WAKE_WORD_PREDICATE],
                         capture_output=True, text=True).stdout
    notes = []
    if re.search(r"status unavailable \(.*microphone", out, re.I):
        notes.append("wake word: no Microphone permission")
    elif "status unavailable" in out:
        notes.append("wake word unavailable (no microphone or speech model)")
    return notes


def run_profile(name, args, app, domain, build=""):
    profile = load_profile(name)
    root = tempfile.mkdtemp(prefix="ironpet-bench-")
    log_path = os.path.join(root, "bench-app.log")
    log = None
    proc = None
    top_holder = []
    defaults = Defaults(domain)
    defaults.save()
    try:
        write_root(root, profile)
        started_at = time.time()
        env = {**os.environ, "IRONPET_ROOT": root}
        # Command-line defaults hide the saved draft, attachments and open chat of an installed copy.
        fresh = ["-chatAttachments", "()", "-chatDraft", "", "-chatThread", ""]
        log = open(log_path, "w")
        proc = subprocess.Popen([os.path.join(app, "Contents", "MacOS", "IronPet"), *fresh], env=env,
                                stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        if not wait_for(lambda: os.path.exists(os.path.join(root, "port")) or proc.poll() is not None, 30):
            raise RuntimeError("the app did not write its port file within 30 s")
        if proc.poll() is not None:
            raise RuntimeError(f"the app exited with code {proc.returncode}")
        wait_for(lambda: os.path.exists(os.path.join(root, "token")), 10)
        time.sleep(2)
        count = profile["automations"].get("withHistory", 0)
        if count:
            seed_history(root, count)
        print(f"[{name}{' ' + build if build else ''}] settling {args.settle} s", file=sys.stderr, flush=True)
        time.sleep(args.settle)
        if proc.poll() is not None:
            raise RuntimeError(f"the app exited with code {proc.returncode} while settling")
        cpu_before, assert_before = cpu_seconds(proc.pid), assertions(proc.pid)
        print(f"[{name}{' ' + build if build else ''}] sampling {args.minutes} min", file=sys.stderr, flush=True)
        with LoadWatch() as load:
            samples = sample_top(proc.pid, int(args.minutes * 60), top_holder)
        cpu_after, assert_after = cpu_seconds(proc.pid), assertions(proc.pid)
        summary = summarize_top(samples)
        if not summary or cpu_before is None or cpu_after is None:
            raise RuntimeError("no samples: the app quit during the run")
        notes = notes_from_log(started_at)
        if load.peak > args.max_load:
            notes.append(f"noisy: load rose to {load.peak:.1f}, above {args.max_load:g}")
        return {
            "profile": name,
            "build": build,
            **summary,
            "cpu_seconds": cpu_after - cpu_before,
            "assertions": sorted(set(assert_before + assert_after)),
            "notes": notes,
            "load": f"{load.first:.0f} to {load.last:.0f}, peak {load.peak:.1f}",
            "noisy": load.peak > args.max_load,
        }
    finally:
        for p in top_holder:
            if p.poll() is None:
                p.kill()
        stop_app(proc)
        if log:
            log.close()
        defaults.restore()
        shutil.rmtree(root, ignore_errors=True)


HEADER = ("| Profile | Build | Avg CPU % | Peak CPU % | Wakeups/s | Peak wakeups/s | Power | CPU s | Assertions | Load avg | Notes |\n"
          "|---|---|---|---|---|---|---|---|---|---|---|")


def row(r):
    held = "<br>".join(r["assertions"]) or "none"
    # A permission or microphone gap is "not measured"; a noisy run is measured but weak.
    notes = "; ".join(("not measured: " + n) if not n.startswith("noisy") else n for n in r["notes"])
    return (f"| {r['profile']} | {r.get('build') or '-'} | {r['avg_cpu']:.2f} | {r['peak_cpu']:.1f} | {r['wakeups']:.1f} "
            f"| {r['peak_wakeups']:.0f} | {r['power']:.2f} | {r['cpu_seconds']:.1f} | {held} | {r['load']} | {notes} |")


def main():
    parser = argparse.ArgumentParser(description="Idle CPU, wakeups and sleep assertions of an ironpet release build.")
    parser.add_argument("--profile", default="idle-default", help="a profile name, or 'all'")
    parser.add_argument("--minutes", type=float, default=10, help="sampling time per profile")
    parser.add_argument("--settle", type=int, default=60, help="seconds to wait after launch before sampling")
    parser.add_argument("--app", default=DEFAULT_APP, help="the .app to measure (default build/IronPet.app)")
    parser.add_argument("--label", default="", help="a name for --app in the Build column")
    parser.add_argument("--compare-app", help="a second .app. Each profile then runs on both builds one after the other, so a "
                        "before and after pair shares one time window. The order alternates from one profile to the next.")
    parser.add_argument("--compare-label", default="compare", help="a name for --compare-app in the Build column")
    parser.add_argument("--max-load", type=float, default=4.0, help="a run during which the load average rises above this is marked noisy")
    parser.add_argument("--list", action="store_true", help="list the profiles and exit")
    args = parser.parse_args()
    if args.list:
        for n in profile_names():
            print(f"{n}: {load_profile(n)['description']}")
        return 0
    names = profile_names() if args.profile == "all" else args.profile.split(",")
    # `all` runs the defaults first, then all-on, then the one-off variants. A list keeps the order given.
    if args.profile == "all":
        names.sort(key=lambda n: (n != "idle-default", n != "idle-all-on", n))
    unknown = [n for n in names if n not in profile_names()]
    if unknown:
        print(f"power_bench: unknown profile {unknown[0]}. Profiles: {', '.join(profile_names())}", file=sys.stderr)
        return 2
    builds = [(args.label, args.app)] + ([(args.compare_label, args.compare_app)] if args.compare_app else [])
    for _, path in builds:
        exe = os.path.join(path, "Contents", "MacOS", "IronPet")
        if not os.path.exists(exe):
            print(f"power_bench: {exe} is missing. Build it with: buildslot -- ./scripts/bundle.sh", file=sys.stderr)
            return 2
    if running_ironpet():
        print(f"power_bench: IronPet already runs (pid {', '.join(running_ironpet())}). Quit it first, so the two do not share defaults "
              "and the measurement is clean.", file=sys.stderr)
        return 2
    # SIGTERM raises like Ctrl-C, so the finally blocks quit the app and delete the folder.
    def on_sigterm(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, on_sigterm)
    print(HEADER, flush=True)
    status = 0
    try:
        for i, n in enumerate(names):
            # Alternate which build goes first, so a slow drift of the machine does not favour one of them.
            for label, path in (builds if i % 2 == 0 else builds[::-1]):
                try:
                    print(row(run_profile(n, args, path, bundle_id(path), label)), flush=True)
                except (RuntimeError, OSError, urllib.error.URLError, ValueError) as e:
                    print(f"| {n} | {label or '-'} | | | | | | | | | failed: {e} |", flush=True)
                    status = 1
                time.sleep(3)
    except KeyboardInterrupt:
        print("power_bench: interrupted", file=sys.stderr)
        return 130
    return status


if __name__ == "__main__":
    sys.exit(main())
