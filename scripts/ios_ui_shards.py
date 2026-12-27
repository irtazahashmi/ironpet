#!/usr/bin/env python3
"""Plans how ci.yml's iPhone UI tests split over parallel jobs, and checks that the shards ran every test exactly once.

Test ids are "Class/method" (no module, no parentheses). Subcommands:

  enumerate ENUM.json        Test ids from `xcodebuild -enumerate-tests -test-enumeration-format json`, one per line.
  scan DIR                   Classes that declare test methods directly (a source scan, to cross-check the enumeration).
  crosscheck TESTS DIR       Fails when the scan finds a class that the enumerated TESTS list does not have.
  durations RESULTS.json...  Seconds per class from `xcresulttool get test-results tests` output, as JSON.
  ran RESULTS.json           Test ids a shard ran, one per line, from the same xcresulttool output.
  total RESULTS.json...      Total seconds of all tests in xcresulttool output (the unit tests).
  plan TESTS -n N            The shard matrix as JSON for `fromJSON`. A class goes whole into one shard, longest first
                             into the lightest shard. A class without a known time gets the median of the known ones,
                             and with no known time at all every test counts one. With --unit-in-shard-1 the entry of
                             shard 1 has unit=true and starts with --unit-seconds.
  check TESTS RAN...         Fails and names every test that no shard ran or that ran more than once.
"""
import argparse
import json
import re
import statistics
import sys
from pathlib import Path

TARGET = "IronPetRemoteUITests"


def normalize(identifier):
    """'IronPetRemoteUITests/ChatFindUITests/testX()' -> 'ChatFindUITests/testX'."""
    parts = identifier.split("/")
    if parts and parts[0] == TARGET:
        parts = parts[1:]
    if len(parts) != 2:
        return None
    return parts[0] + "/" + re.sub(r"\(\)$", "", parts[1])


def walk_enumeration(node, found):
    if isinstance(node, dict):
        identifier = node.get("identifier")
        if isinstance(identifier, str):
            test_id = normalize(identifier)
            if test_id:
                found.add(test_id)
        for value in node.values():
            walk_enumeration(value, found)
    elif isinstance(node, list):
        for item in node:
            walk_enumeration(item, found)


def enumerate_tests(path):
    data = json.loads(Path(path).read_text())
    if data.get("errors"):
        raise SystemExit("the enumeration reported errors: " + "; ".join(data["errors"]))
    found = set()
    for value in data.get("values", []):
        # Only the enabled tests count. A disabled test is not run.
        walk_enumeration(value.get("enabledTests", []), found)
    return sorted(found)


CLASS_RE = re.compile(r"^\s*(?:final\s+)?class\s+(\w+)\s*:\s*XCTestCase\b", re.M)
FUNC_RE = re.compile(r"^\s*func\s+(test\w*)\s*\(", re.M)


def scan_classes(directory):
    """Classes that inherit XCTestCase directly and declare at least one test method, with those methods."""
    classes = {}
    for path in sorted(Path(directory).rglob("*.swift")):
        text = path.read_text()
        matches = list(CLASS_RE.finditer(text))
        for i, match in enumerate(matches):
            end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
            methods = FUNC_RE.findall(text[match.end():end])
            if methods:
                classes[match.group(1)] = sorted(methods)
    return classes


def crosscheck(tests, directory):
    have = {t.split("/")[0] for t in tests}
    missing = sorted(set(scan_classes(directory)) - have)
    if missing:
        raise SystemExit("the source scan found test classes that the enumeration lacks: " + ", ".join(missing))


def result_nodes(node, suite, out):
    """Collects (class, method, seconds) for every Test Case node of an xcresulttool test-results tree."""
    if isinstance(node, list):
        for item in node:
            result_nodes(item, suite, out)
        return
    if not isinstance(node, dict):
        return
    kind = node.get("nodeType")
    name = node.get("name", "")
    if kind == "Test Suite":
        suite = name
    if kind == "Test Case" and suite:
        seconds = node.get("durationInSeconds")
        if seconds is None:
            seconds = parse_duration(node.get("duration"))
        out.append((suite, re.sub(r"\(\)$", "", name), seconds))
        return  # retries are Repetition children, not extra test cases
    result_nodes(node.get("children", []), suite, out)


def parse_duration(value):
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        total, seen = 0.0, False
        for number, unit in re.findall(r"([\d.]+)\s*(ms|s|m|h)", value):
            total += float(number) * {"ms": 0.001, "s": 1, "m": 60, "h": 3600}[unit]
            seen = True
        return total if seen else None
    return None


def load_results(path):
    out = []
    result_nodes(json.loads(Path(path).read_text()).get("testNodes", []), None, out)
    return out


def durations(paths):
    totals = {}
    for path in paths:
        for cls, _method, seconds in load_results(path):
            if seconds is not None:
                totals[cls] = totals.get(cls, 0.0) + seconds
    return totals


def plan(tests, shards, known, unit_in_shard_1=False, unit_seconds=0.0):
    by_class = {}
    for test in tests:
        by_class.setdefault(test.split("/")[0], []).append(test)
    weights = {}
    if known:
        median = statistics.median(known.values())
        for cls in by_class:
            weights[cls] = known.get(cls, median)
    else:
        for cls, members in by_class.items():
            weights[cls] = float(len(members))
    shards = max(1, min(shards, len(by_class)))
    loads = [0.0] * shards
    if unit_in_shard_1 and known:
        loads[0] = float(unit_seconds)  # shard 1 runs the unit tests first, so it starts with their time
    assigned = [[] for _ in range(shards)]
    for cls in sorted(by_class, key=lambda c: (-weights[c], c)):
        lightest = min(range(shards), key=lambda i: (loads[i], i))
        assigned[lightest].append(cls)
        loads[lightest] += weights[cls]
    include = []
    for i, classes in enumerate(assigned):
        classes.sort()
        include.append({
            "shard": i + 1,
            "classes": " ".join(classes),
            "only": " ".join("-only-testing:%s/%s" % (TARGET, c) for c in classes),
            "unit": "true" if unit_in_shard_1 and i == 0 else "false",
            "tests": sum(len(by_class[c]) for c in classes),
            "estimated_seconds": round(loads[i]),
        })
    return {"include": include}


def check(tests, ran_paths):
    expected = set(tests)
    counts = {}
    for path in ran_paths:
        for line in Path(path).read_text().split():
            counts[line] = counts.get(line, 0) + 1
    problems = []
    for test in sorted(expected - set(counts)):
        problems.append("not run by any shard: " + test)
    for test, n in sorted(counts.items()):
        if n > 1:
            problems.append("run %d times: %s" % (n, test))
        if test not in expected:
            problems.append("ran but was not planned: " + test)
    if problems:
        print("\n".join(problems))
        return 1
    print("every one of the %d UI tests ran exactly once across %d shards" % (len(expected), len(ran_paths)))
    return 0


def read_tests(path):
    return sorted(set(Path(path).read_text().split()))


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("enumerate").add_argument("file")
    sub.add_parser("scan").add_argument("dir")
    p = sub.add_parser("crosscheck")
    p.add_argument("tests")
    p.add_argument("dir")
    sub.add_parser("durations").add_argument("files", nargs="+")
    sub.add_parser("ran").add_argument("file")
    p = sub.add_parser("plan")
    p.add_argument("tests")
    p.add_argument("-n", type=int, required=True)
    p.add_argument("--durations")
    p.add_argument("--unit-in-shard-1", action="store_true")
    p.add_argument("--unit-seconds", type=float, default=0.0)
    sub.add_parser("total").add_argument("files", nargs="+")
    p = sub.add_parser("check")
    p.add_argument("tests")
    p.add_argument("ran", nargs="+")
    args = parser.parse_args(argv)

    if args.command == "enumerate":
        tests = enumerate_tests(args.file)
        if not tests:
            raise SystemExit("the enumeration lists no UI test")
        print("\n".join(tests))
    elif args.command == "scan":
        for cls, methods in scan_classes(args.dir).items():
            print(cls, len(methods))
    elif args.command == "crosscheck":
        crosscheck(read_tests(args.tests), args.dir)
    elif args.command == "durations":
        print(json.dumps(durations(args.files), sort_keys=True))
    elif args.command == "ran":
        print("\n".join(sorted("%s/%s" % (c, m) for c, m, _ in load_results(args.file))))
    elif args.command == "plan":
        known = json.loads(Path(args.durations).read_text()) if args.durations else {}
        print(json.dumps(plan(read_tests(args.tests), args.n, known, args.unit_in_shard_1, args.unit_seconds),
                         separators=(",", ":")))
    elif args.command == "total":
        print(round(sum(durations(args.files).values())))
    elif args.command == "check":
        return check(read_tests(args.tests), args.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
