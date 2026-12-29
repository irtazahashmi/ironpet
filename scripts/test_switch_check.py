#!/usr/bin/env python3
"""Tests for the pure parts of scripts/switch_check.py: the refusal rules, the snapshot comparison and the step runner."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import switch_check as sc


class WithoutNextRunTests(unittest.TestCase):
    def test_drops_the_key_at_any_depth(self):
        value = {"a": 1, "next_run": 5, "b": [{"next_run": 1, "c": 2}]}
        self.assertEqual(sc.without_next_run(value), {"a": 1, "b": [{"c": 2}]})


class RefusalTests(unittest.TestCase):
    def test_unset_root(self):
        self.assertIn("IRONPET_ROOT is not set", sc.refusal({}, [47391]))

    def test_real_data_folder(self):
        home = "/Users/someone"
        self.assertIn("real data folder", sc.refusal({"IRONPET_ROOT": f"{home}/.ironpet"}, [], home=home))
        self.assertIn("real data folder", sc.refusal({"IRONPET_ROOT": f"{home}/.ironpet/sub"}, [], home=home))

    def test_real_port(self):
        self.assertIn("47380", sc.refusal({"IRONPET_ROOT": "/tmp/made-up/ironpet"}, [47391, 47380]))

    def test_made_up_folder_and_port_pass(self):
        self.assertIsNone(sc.refusal({"IRONPET_ROOT": "/tmp/made-up/ironpet"}, [47391], home="/Users/someone"))

    def test_non_empty_root_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertIsNone(sc.refusal({"IRONPET_ROOT": d}, [47391], home="/Users/someone"))
            open(os.path.join(d, "file"), "w").close()
            self.assertIn("not empty", sc.refusal({"IRONPET_ROOT": d}, [47391], home="/Users/someone"))

    def test_lock_is_free_reads_instance_lock(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertTrue(sc.lock_is_free(d))
            import fcntl
            with open(os.path.join(d, "instance.lock"), "w") as f:
                fcntl.flock(f, fcntl.LOCK_EX)
                self.assertFalse(sc.lock_is_free(d))

    def test_main_refuses_before_starting_anything(self):
        old = os.environ.pop("IRONPET_ROOT", None)
        try:
            self.assertEqual(sc.main([]), 2)
        finally:
            if old is not None:
                os.environ["IRONPET_ROOT"] = old


class FrontPidTests(unittest.TestCase):
    def test_the_listen_value_comes_from_the_argument_line(self):
        text = "123\nserve --tls /d/tls --listen 192.168.1.20:47380 --upstream 47381\n"
        self.assertEqual(sc.front_listen_of(text), "192.168.1.20:47380")

    def test_a_file_without_the_argument_gives_none(self):
        self.assertIsNone(sc.front_listen_of("123\nserve --tls /d\n"))
        self.assertIsNone(sc.front_listen_of("123\n"))
        self.assertIsNone(sc.front_listen_of(""))


class DiffTests(unittest.TestCase):
    def test_equal(self):
        self.assertEqual(sc.diff({"a": [1, {"b": 2}]}, {"a": [1, {"b": 2}]}), [])

    def test_changed_added_removed(self):
        self.assertEqual(sc.diff({"a": 1, "b": 2}, {"a": 2, "c": 3}), ["a", "b", "c"])

    def test_list_length(self):
        self.assertEqual(sc.diff({"a": [1]}, {"a": [1, 2]}), ["a"])

    def test_allowed_field_with_wildcard(self):
        before = {"devices": [{"id": "x", "last_seen": 1}]}
        after = {"devices": [{"id": "x", "last_seen": 2}]}
        self.assertEqual(sc.diff(before, after), [])
        after["devices"][0]["id"] = "y"
        self.assertEqual(sc.diff(before, after), ["devices.0.id"])

    def test_allowed_differences_have_reasons(self):
        self.assertTrue(all(reason.strip() for reason in sc.ALLOWED_DIFFERENCES.values()))

    def test_contains(self):
        self.assertTrue(sc.contains({"a": [1, 2, 3], "b": 1}, {"a": [1, 3]}))
        self.assertFalse(sc.contains({"a": [1]}, {"a": [1, 3]}))

    def test_key_names_hides_values(self):
        self.assertEqual(sc.key_names({"k": "secret", "n": [1]}), {"k": "str", "n": ["int"]})


class ProcessTests(unittest.TestCase):
    def test_matching_processes(self):
        ps = "  10 /x/.build/debug/IronPetHost --port 1\n  11 /bin/zsh\n  12 python3 switch_check.py /x/.build/debug/IronPet\n"
        self.assertEqual(sc.matching_processes(ps, ["/x/.build/debug/IronPetHost"], 12), ["10"])
        # IronPet is not IronPetHost
        self.assertEqual(sc.matching_processes(ps, ["/x/.build/debug/IronPet"], 12), [])

    def test_wait_survives_a_refused_connection(self):
        calls = []

        def predicate():
            calls.append(1)
            if len(calls) < 3:
                raise OSError("connection refused")
            return True
        self.assertTrue(sc.wait(predicate, timeout=5, interval=0))


class RunnerTests(unittest.TestCase):
    def run_with(self, results):
        lines, ran = [], []

        def step(name, ok):
            def go():
                ran.append(name)
                if not ok:
                    raise sc.StepFailed("it broke")
                return "detail"
            return name, go
        code, passed, failed = sc.run_steps([step(n, ok) for n, ok in results], lines.append)
        return code, passed, failed, ran, lines

    def test_all_pass_exits_zero(self):
        code, passed, failed, ran, lines = self.run_with([("one", True), ("two", True)])
        self.assertEqual((code, passed, failed), (0, ["one", "two"], None))
        self.assertEqual(lines, ["PASS one (detail)", "PASS two (detail)"])

    def test_failed_step_exits_one_names_the_step_and_stops(self):
        code, passed, failed, ran, lines = self.run_with([("one", True), ("two", False), ("three", True)])
        self.assertEqual((code, passed, failed, ran), (1, ["one"], "two", ["one", "two"]))
        self.assertEqual(lines[-1], "FAIL two: it broke")

    def test_unexpected_error_is_a_failed_step(self):
        def boom():
            raise OSError("no such file")
        code, _, failed = sc.run_steps([("x", boom)], lambda line: None)
        self.assertEqual((code, failed), (1, "x"))


if __name__ == "__main__":
    unittest.main()
