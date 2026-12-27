#!/usr/bin/env python3
"""Tests for scripts/ios_ui_shards.py. Run: python3 scripts/test_ios_ui_shards.py"""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("ios_ui_shards.py")
sys.path.insert(0, str(SCRIPT.parent))
import ios_ui_shards as shards  # noqa: E402

TESTS = [
    "AlphaUITests/testA1", "AlphaUITests/testA2", "AlphaUITests/testA3",
    "BetaUITests/testB1", "GammaUITests/testG1", "GammaUITests/testG2",
    "DeltaUITests/testD1", "EpsilonUITests/testE1",
]


def planned_tests(matrix):
    out = []
    for shard in matrix["include"]:
        for cls in shard["classes"].split():
            out += [t for t in TESTS if t.split("/")[0] == cls]
    return out


class PlanTests(unittest.TestCase):
    def test_every_class_lands_in_exactly_one_shard(self):
        for n in (1, 2, 3, 5, 20):
            matrix = shards.plan(TESTS, n, {})
            self.assertEqual(sorted(planned_tests(matrix)), sorted(TESTS))
            self.assertLessEqual(len(matrix["include"]), 5, "never more shards than classes")
            self.assertTrue(all(s["classes"] for s in matrix["include"]), "no empty shard")

    def test_longest_first_into_the_lightest_shard(self):
        known = {"AlphaUITests": 600, "BetaUITests": 300, "GammaUITests": 300, "DeltaUITests": 200, "EpsilonUITests": 100}
        loads = sorted(s["estimated_seconds"] for s in shards.plan(TESTS, 2, known)["include"])
        # Longest first: 600 | 300 + 300, then 200 goes to the first shard and 100 to the second.
        self.assertEqual(loads, [700, 800])

    def test_a_class_without_a_time_gets_the_median(self):
        known = {"AlphaUITests": 100, "BetaUITests": 300, "GammaUITests": 200}
        matrix = shards.plan(TESTS, 1, known)
        self.assertEqual(matrix["include"][0]["estimated_seconds"], 100 + 300 + 200 + 200 + 200)

    def test_without_times_a_test_counts_one(self):
        matrix = shards.plan(TESTS, 2, {})
        self.assertEqual(sorted(s["tests"] for s in matrix["include"]), [4, 4])

    def test_a_new_class_lands_in_a_shard_without_a_list_edit(self):
        matrix = shards.plan(TESTS + ["ZetaUITests/testZ1"], 3, {})
        self.assertIn("ZetaUITests", " ".join(s["classes"] for s in matrix["include"]))
        self.assertIn("-only-testing:IronPetRemoteUITests/ZetaUITests", " ".join(s["only"] for s in matrix["include"]))


class UnitInShardOneTests(unittest.TestCase):
    def test_exactly_one_shard_runs_the_unit_tests_and_it_is_shard_1(self):
        matrix = shards.plan(TESTS, 2, {}, unit_in_shard_1=True)
        self.assertEqual([(s["shard"], s["unit"]) for s in matrix["include"]], [(1, "true"), (2, "false")])
        self.assertEqual(sorted(planned_tests(matrix)), sorted(TESTS))

    def test_shard_1_gets_less_ui_work_by_the_unit_time(self):
        known = {"AlphaUITests": 300, "BetaUITests": 300, "GammaUITests": 300, "DeltaUITests": 300, "EpsilonUITests": 300}
        matrix = shards.plan(TESTS, 2, known, unit_in_shard_1=True, unit_seconds=600)
        classes = [len(s["classes"].split()) for s in matrix["include"]]
        self.assertEqual(classes, [2, 3])

    def test_without_the_flag_no_shard_runs_unit_tests(self):
        self.assertTrue(all(s["unit"] == "false" for s in shards.plan(TESTS, 3, {})["include"]))


class CheckTests(unittest.TestCase):
    def run_check(self, ran_lists):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "tests.txt").write_text("\n".join(TESTS))
            paths = []
            for i, lines in enumerate(ran_lists):
                (tmp / ("ran%d.txt" % i)).write_text("\n".join(lines))
                paths.append(str(tmp / ("ran%d.txt" % i)))
            return subprocess.run([sys.executable, str(SCRIPT), "check", str(tmp / "tests.txt")] + paths,
                                  capture_output=True, text=True)

    def test_passes_when_each_test_ran_once(self):
        result = self.run_check([TESTS[:4], TESTS[4:]])
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_fails_naming_a_dropped_class(self):
        kept = [t for t in TESTS if not t.startswith("GammaUITests")]
        result = self.run_check([kept[:3], kept[3:]])
        self.assertEqual(result.returncode, 1)
        self.assertIn("not run by any shard: GammaUITests/testG1", result.stdout)
        self.assertIn("not run by any shard: GammaUITests/testG2", result.stdout)

    def test_fails_naming_a_test_that_ran_twice(self):
        result = self.run_check([TESTS, ["BetaUITests/testB1"]])
        self.assertEqual(result.returncode, 1)
        self.assertIn("run 2 times: BetaUITests/testB1", result.stdout)


class ParseTests(unittest.TestCase):
    def test_enumeration_flat_format(self):
        data = {"values": [{"enabledTests": [
            {"identifier": "IronPetRemoteUITests/ChatFindUITests/testX()"},
            {"identifier": "IronPetRemoteUITests/ChatFindUITests/testY()"}], "disabledTests": [
            {"identifier": "IronPetRemoteUITests/OffUITests/testZ()"}]}]}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "e.json"
            path.write_text(json.dumps(data))
            self.assertEqual(shards.enumerate_tests(path), ["ChatFindUITests/testX", "ChatFindUITests/testY"])

    def test_enumeration_errors_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "e.json"
            path.write_text(json.dumps({"errors": ["no device"], "values": []}))
            with self.assertRaises(SystemExit):
                shards.enumerate_tests(path)

    def test_results_give_times_per_class_and_ignore_repetitions(self):
        data = {"testNodes": [{"nodeType": "UI test bundle", "name": "IronPetRemoteUITests", "children": [
            {"nodeType": "Test Suite", "name": "AlphaUITests", "children": [
                {"nodeType": "Test Case", "name": "testA1()", "durationInSeconds": 10.5, "children": [
                    {"nodeType": "Repetition", "name": "Run 1"}, {"nodeType": "Repetition", "name": "Run 2"}]},
                {"nodeType": "Test Case", "name": "testA2()", "duration": "1m 5s"}]}]}]}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "r.json"
            path.write_text(json.dumps(data))
            self.assertEqual(shards.durations([path]), {"AlphaUITests": 75.5})
            self.assertEqual([(c, m) for c, m, _ in shards.load_results(path)],
                             [("AlphaUITests", "testA1"), ("AlphaUITests", "testA2")])

    def test_scan_finds_classes_with_test_methods_and_the_cross_check_names_a_missing_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "A.swift").write_text(
                "final class OneUITests: XCTestCase {\n func testA() {}\n}\n"
                "class TwoUITests: XCTestCase {\n func testB() {}\n}\n"
                "class Helper: XCTestCase {\n func helper() {}\n}\n")
            self.assertEqual(sorted(shards.scan_classes(tmp)), ["OneUITests", "TwoUITests"])
            with self.assertRaises(SystemExit) as raised:
                shards.crosscheck(["OneUITests/testA"], tmp)
            self.assertIn("TwoUITests", str(raised.exception))
            shards.crosscheck(["OneUITests/testA", "TwoUITests/testB"], tmp)


if __name__ == "__main__":
    unittest.main()
