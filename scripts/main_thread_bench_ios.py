#!/usr/bin/env python3
"""Measures which work blocks the main thread of the iPhone app, in the simulator, while existing UI tests drive it.

    buildslot -- xcodebuild build-for-testing -project iOS/IronPetRemote.xcodeproj -scheme IronPetRemote \\
        -destination 'generic/platform=iOS Simulator' -derivedDataPath build/ios-dd
    python3 scripts/main_thread_bench_ios.py --derived-data build/ios-dd --scenario all
    python3 scripts/main_thread_bench_ios.py --list

Each scenario is one UI test class that the CI already runs, so the data is the sample data and the mock Mac those tests seed. The
script runs the class in a simulator slot (`simslot`), after it writes `mainThreadProbe=<file>` into the simulator's global defaults,
which the app reads as the launch argument `-mainThreadProbe <file>` does. The probe appends to the file, so an app that a test
relaunches keeps its lines. The table has the columns of scripts/main_thread_bench.py. Four things to read it by:

  * The numbers come from the simulator on a Mac, which is faster than a phone, and XCUITest asks the app for its accessibility tree
    while it runs, which adds main-thread work that a person's use does not. Compare two runs of this script, not the absolute values.
  * Frames of XCUITest's accessibility snapshots (XCT..., AXUIElement...) are left out of the causes, since a person's use does not
    run them. The work they trigger inside the app's own frames (a layout pass the query forces) is still counted.
  * "sample" causes come from `sample` runs of 3 s repeated while the test runs, summed. Counts are inclusive and in ms, and the
    test's idle waits are in them only as the frames the app was in, never as waiting.
  * A scenario that no UI test drives is listed with the reason, and not measured.
"""
import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import main_thread_bench as mb  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCENARIOS = {
    "launch-demo": ("DemoModeUITests", "the app launches and the demo's sample Mac fills every tab"),
    "open-long-chat": ("ChatPagingUITests", "a long chat opens on its newest page and loads the page before it"),
    "stream": ("ChatStreamingUITests", "a reply streams into the chat in many steps"),
    "open-saved-session": ("ThreadPagingUITests", "a saved session of 300 messages opens and pages"),
    "pair-and-sync": ("IronPetRemoteUITests", "the phone pairs with a mock Mac and loads its screens"),
}
NOT_MEASURED = {
    "send": "no UI test sends a message to the phone's own agent without a network model, and no stub model exists",
    "upload": "no UI test uploads a file or photo to a Mac that the probe can attribute; AttachPhoto needs the system picker",
}


def xctestrun(derived):
    found = sorted(glob.glob(os.path.join(derived, "Build", "Products", "*.xctestrun")))
    if not found:
        raise RuntimeError(f"no .xctestrun under {derived}/Build/Products. Run build-for-testing first (see --help)")
    return found[0]


# Work the UI test asks for: XCUITest reads the accessibility tree of the app, which a person's use does not. Left out of the causes.
TEST_INDUCED = re.compile(r"^(__XCT|-\[XCT|\+\[XCT|AXUIElement|_?_?AX[A-Z_]|-\[UIAccessibility|_AX|-\[_?UIAccessibility|-\[NSObject\(UIAccessibility)")


def app_pid():
    out = subprocess.run(["pgrep", "-f", "IronPetRemote.app/IronPetRemote"], capture_output=True, text=True).stdout.split()
    return out[0] if out else None


def sample_loop(stop, folder, totals):
    """While the test runs: sample the app's main thread for 3 s, again and again, and add the counts. The app is a process of the Mac."""
    n = 0
    while not stop.is_set():
        pid = app_pid()
        if not pid:
            stop.wait(1)
            continue
        n += 1
        out = os.path.join(folder, f"sample-{n}.txt")
        subprocess.run(["sample", pid, "3", "-file", out], capture_output=True)
        if os.path.exists(out):
            for frame, count in mb.main_thread_frames(open(out, errors="replace").read()).items():
                if not TEST_INDUCED.match(frame):
                    totals[frame] = totals.get(frame, 0) + count
            os.unlink(out)
        stop.wait(2)


def run(name, args):
    test_class, _ = SCENARIOS[name]
    folder = tempfile.mkdtemp(prefix="ironpet-mtbench-ios-")
    probe = os.path.join(folder, "probe.jsonl")
    script = (
        'xcrun simctl boot "$SIMSLOT_UDID" 2>/dev/null; xcrun simctl bootstatus "$SIMSLOT_UDID" -b >/dev/null 2>&1; '
        f'xcrun simctl spawn "$SIMSLOT_UDID" defaults write -g mainThreadProbe "{probe}"; '
        f'xcodebuild test-without-building -xctestrun "{xctestrun(args.derived_data)}" -destination "id=$SIMSLOT_UDID" '
        f'-only-testing:IronPetRemoteUITests/{test_class}; code=$?; '
        'xcrun simctl spawn "$SIMSLOT_UDID" defaults delete -g mainThreadProbe; exit $code'
    )
    try:
        started = time.time()
        stop, totals = threading.Event(), {}
        sampler = threading.Thread(target=sample_loop, args=(stop, folder, totals), daemon=True)
        sampler.start()
        proc = subprocess.run(["simslot", "--", "sh", "-c", script], capture_output=True, text=True)
        ended = time.time()
        stop.set()
        sampler.join(20)
        log = proc.stdout + proc.stderr
        if args.keep:
            os.makedirs(args.keep, exist_ok=True)
            with open(os.path.join(args.keep, f"ios-{name}.log"), "w") as f:
                f.write(log)
            if os.path.exists(probe):
                shutil.copy(probe, os.path.join(args.keep, f"ios-probe-{name}.jsonl"))
        summary = mb.summarize(mb.read_passes(probe, started, ended), ended - started)
        note = f"{ended - started:.0f} s run of {test_class}; "
        note += "tests passed" if proc.returncode == 0 else f"xcodebuild exited {proc.returncode}"
        return mb.table_row(name, summary, mb.top_frames(totals), note), {"scenario": name, "seconds": ended - started, **summary, "sample": mb.top_frames(totals)}
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description="Main-thread blockers of the iPhone app in the simulator.")
    parser.add_argument("--derived-data", default=os.path.join(REPO, "build", "ios-dd"), help="the -derivedDataPath of build-for-testing")
    parser.add_argument("--scenario", default="all", help="a comma-separated list of scenarios, or 'all'")
    parser.add_argument("--keep", help="a folder to copy each scenario's xcodebuild log and probe file into")
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    if args.list:
        for n, (cls, text) in SCENARIOS.items():
            print(f"{n} ({cls}): {text}")
        for n, why in NOT_MEASURED.items():
            print(f"{n}: not measured: {why}")
        return 0
    names = list(SCENARIOS) if args.scenario == "all" else args.scenario.split(",")
    unknown = [n for n in names if n not in SCENARIOS]
    if unknown:
        print(f"main_thread_bench_ios: unknown scenario {unknown[0]}. Scenarios: {', '.join(SCENARIOS)}", file=sys.stderr)
        return 2
    print(mb.HEADER, flush=True)
    status = 0
    for n in names:
        print(f"[{n}] {SCENARIOS[n][1]}", file=sys.stderr, flush=True)
        try:
            print(run(n, args)[0], flush=True)
        except (RuntimeError, OSError) as e:
            print(f"| {n} | | | | | failed: {e} |", flush=True)
            status = 1
    for n, why in NOT_MEASURED.items():
        print(f"| {n} | | | | | not measured: {why} |", flush=True)
    return status


if __name__ == "__main__":
    sys.exit(main())
