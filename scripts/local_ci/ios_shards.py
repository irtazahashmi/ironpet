#!/usr/bin/env python3
"""Splits the IronPetRemoteUITests classes into shards for scripts/local_ci/ios.sh. Python 3.9, standard library only.

There is no list of classes to edit. The classes come from the built test bundle (scan and enumerated must agree), and the
shards are balanced by the class times of the last local run.

  ios_shards.py scan <folder>                       class names found in the Swift sources, one per line
  ios_shards.py enumerated <enumeration.json>       class names in the output of xcodebuild -enumerate-tests, one per line
  ios_shards.py compare <folder> <enumeration.json> exit 1 and print the difference when the two lists differ
  ios_shards.py plan <shards> <classes file> <durations.json>   JSON: {"shards": [{"classes": [...], "estimate": seconds}]}
  ios_shards.py record <durations.json> <tests.json>...         merge the class times of xcresulttool "get test-results tests" files
  ios_shards.py verify <enumeration.json> <tests.json>...       exit 1 when an enumerated test has no result (it did not run), or has two
"""
import json
import os
import pathlib
import re
import statistics
import sys

BASE = "XCTestCase"
CLASS_RE = re.compile(r"^\s*(?:(?:final|open|public|internal)\s+)*class\s+(\w+)\s*:\s*(\w+)", re.M)


def scan(folder):
    """Classes that derive, directly or through another class of the folder, from XCTestCase."""
    parent = {}
    for path in sorted(pathlib.Path(folder).glob("*.swift")):
        for name, base in CLASS_RE.findall(path.read_text(encoding="utf-8")):
            parent[name] = base
    found = set()
    for name in parent:
        seen, cur = set(), name
        while cur in parent and cur not in seen:
            seen.add(cur)
            cur = parent[cur]
        if cur == BASE:
            found.add(name)
    return found


def enumerated(path):
    """Classes of the enabled tests. An identifier is Target/Class/method()."""
    data = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
    found = set()
    for value in data.get("values", []):
        for test in value.get("enabledTests", []):
            parts = test["identifier"].split("/")
            if len(parts) >= 3:
                found.add(parts[1])
    return found


def plan(count, classes, durations):
    """Greedy, longest first, into the shortest shard. A class with no recorded time gets the median of the recorded ones."""
    known = [durations[c] for c in classes if c in durations]
    median = statistics.median(known) if known else 60.0
    timed = sorted(((durations.get(c, median), c) for c in classes), key=lambda t: (-t[0], t[1]))
    shards = [{"classes": [], "estimate": 0.0} for _ in range(max(1, min(count, len(classes) or 1)))]
    for seconds, name in timed:
        target = min(shards, key=lambda s: (s["estimate"], len(s["classes"])))
        target["classes"].append(name)
        target["estimate"] += seconds
    for shard in shards:
        shard["classes"].sort()
        shard["estimate"] = round(shard["estimate"], 1)
    return {"shards": shards, "median": round(median, 1), "unknown": sorted(c for c in classes if c not in durations)}


def class_times(tests_json):
    """{class: seconds} from `xcresulttool get test-results tests`: the sum of the test case times of each suite."""
    data = json.loads(pathlib.Path(tests_json).read_text(encoding="utf-8"))
    times = {}

    def walk(node, suite):
        kind = node.get("nodeType")
        if kind == "Test Suite" and "/" not in node.get("name", ""):
            suite = node["name"]
        if kind == "Test Case" and suite:
            times[suite] = times.get(suite, 0.0) + float(node.get("durationInSeconds") or 0.0)
            return
        for child in node.get("children", []):
            walk(child, suite)

    for node in data.get("testNodes", []):
        walk(node, None)
    return times


def record(durations_path, tests_files):
    path = pathlib.Path(durations_path)
    try:
        durations = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        durations = {}
    for tests in tests_files:
        for name, seconds in class_times(tests).items():
            if seconds > 0:
                durations[name] = round(seconds, 1)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".%d.tmp" % os.getpid())
    tmp.write_text(json.dumps(durations, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    tmp.replace(path)


def cases(tests_json):
    """{test id: result} of every test case in an xcresulttool tests file. The id is Class/method(), as in the enumeration."""
    data = json.loads(pathlib.Path(tests_json).read_text(encoding="utf-8"))
    found = {}

    def walk(node):
        if node.get("nodeType") == "Test Case":
            found[node.get("nodeIdentifier") or node.get("name", "")] = node.get("result", "")
            return
        for child in node.get("children", []):
            walk(child)

    for node in data.get("testNodes", []):
        walk(node)
    return found


def enumerated_tests(path):
    data = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
    return {t["identifier"].split("/", 1)[1] for v in data.get("values", []) for t in v.get("enabledTests", []) if "/" in t["identifier"]}


def verify(enumeration, tests_files):
    """Problems, and a summary line. A test that was enumerated but has no result did not run: a shard crashed, timed out, or its
    simulator died. A test with a result in two shards ran twice. Zero tests is a problem."""
    wanted = enumerated_tests(enumeration)
    seen = {}
    for tests in tests_files:
        for test_id, result in cases(tests).items():
            seen.setdefault(test_id, []).append((tests, result))
    problems = []
    if not wanted:
        problems.append("the built test bundle lists no tests")
    if wanted and not seen:
        problems.append("no test ran: no shard left a test result")
    missing = sorted(wanted - set(seen))
    if missing and seen:
        by_class = {}
        for test_id in missing:
            by_class.setdefault(test_id.split("/")[0], []).append(test_id)
        problems += [f"{len(ids)} test(s) of {c} did not run, for example {ids[0]}" for c, ids in sorted(by_class.items())]
    problems += [f"{t} ran in more than one shard" for t in sorted(t for t in seen if t in wanted and len(seen[t]) > 1)]
    problems += [f"{t} ran but is not in the enumerated list" for t in sorted(set(seen) - wanted)]
    ran = [t for t in seen if t in wanted]
    skipped = [t for t in ran if any(r == "Skipped" for _, r in seen[t])]
    summary = f"{len(ran)} of {len(wanted)} enumerated tests have a result, {len(skipped)} of them skipped by the test itself"
    return problems, summary


def main(argv):
    cmd, args = (argv[1], argv[2:]) if len(argv) > 1 else ("", [])
    if cmd == "scan" and len(args) == 1:
        print("\n".join(sorted(scan(args[0]))))
        return 0
    if cmd == "enumerated" and len(args) == 1:
        print("\n".join(sorted(enumerated(args[0]))))
        return 0
    if cmd == "compare" and len(args) == 2:
        on_disk, built = scan(args[0]), enumerated(args[1])
        for name in sorted(on_disk - built):
            print(f"{name} is in the sources but not in the built test bundle (stale build, or a class with no tests)", file=sys.stderr)
        for name in sorted(built - on_disk):
            print(f"{name} is in the built test bundle but the source scan did not find it", file=sys.stderr)
        return 1 if on_disk != built else 0
    if cmd == "plan" and len(args) == 3 and args[0].isdigit():
        classes = [c.strip() for c in pathlib.Path(args[1]).read_text(encoding="utf-8").splitlines() if c.strip()]
        try:
            durations = json.loads(pathlib.Path(args[2]).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            durations = {}
        print(json.dumps(plan(int(args[0]), classes, durations)))
        return 0
    if cmd == "record" and len(args) >= 2:
        record(args[0], args[1:])
        return 0
    if cmd == "verify" and len(args) >= 2:
        problems, summary = verify(args[0], args[1:])
        print(summary)
        for p in problems:
            print(p, file=sys.stderr)
        return 1 if problems else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
