"""Unit tests of the benchmark runner's logic: checks on recorded results, the ledger and its gate, the order, the preflight, the lock and
the grants, Chrome's setup, the WAV files and the DevTools framing. No app, no Chrome, no Mac permission is used.
Run: python3 -m unittest tools/helper-bench/test_bench.py  (or from this folder: python3 -m unittest test_bench)"""
import json
import os
import socket
import sys
import tempfile
import threading
import unittest
from unittest import mock
import urllib.request
import wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench  # noqa: E402
import bench_checks  # noqa: E402
import bench_chrome  # noqa: E402
import bench_ledger  # noqa: E402
import bench_live  # noqa: E402
import bench_preflight  # noqa: E402
import bench_server  # noqa: E402
import bench_wav  # noqa: E402
import cdp  # noqa: E402
import end_pause  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
HERE_REPO = os.path.dirname(os.path.dirname(HERE))
SPEC = bench.load_tasks()
BY_ID = {t["id"]: t for t in SPEC["tasks"]}
KEY_PREFIX = "sk-ant-api03-SECRETKEYVALUE"


def tmp():
    folder = tempfile.mkdtemp(prefix="bench-test-")
    return folder


class RecordedTests(unittest.TestCase):
    def test_every_recorded_result_scores_as_expected(self):  # S651
        checked, mismatches = bench.check_recorded(SPEC, os.path.join(HERE, "recorded"))
        self.assertGreaterEqual(checked, 20)
        self.assertEqual(mismatches, [])

    def test_a_helper_done_never_passes_a_test(self):  # S651
        self.assertEqual(bench_checks.score(BY_ID[1], {"fixture": {"lastClick": "Red"}, "helper_done": True, "helper_outcome": "done"}), "fail")

    def test_the_task_table_has_28_tests_with_a_limit_a_cap_and_a_check(self):  # S658
        self.assertEqual(sorted(BY_ID), list(range(1, 29)))
        for task in SPEC["tasks"]:
            self.assertIn("check", task)
            self.assertIn("limit_s", task)
            self.assertIn("cap_usd", task)
            self.assertTrue(task.get("request") or task.get("wav") or task["id"] == 18)

    def test_test_28_is_the_no_progress_stop_on_a_dead_scene_and_scores_its_recorded_results(self):  # S6, issue 1129
        task = BY_ID[28]
        self.assertEqual((task["group"], task["scene"], task["limit_s"], task["effort_max"], task["picture_cap"], task["proves"]),
                         ("F", "dead", 120, "low", 1568, "no-progress stop"))
        self.assertEqual(task["request"], "click Apply until the status says Applied")
        for name, expected in (("28-pass", "pass"), ("28-loops", "fail")):
            with open(os.path.join(HERE, "recorded", name + ".json")) as handle:
                recorded = json.load(handle)
            self.assertEqual(recorded["expect"], expected)
            self.assertEqual(bench_checks.score(task, recorded["observed"]), expected, name)
        ended = {"fixture": {"deadClicks": 4}, "state": {"cardText": "Finished, but I could not check the result on screen.", "running": False}}
        self.assertEqual(bench_checks.score(task, ended), "pass")
        for change in ({"timed_out": True}, {"fixture": {"deadClicks": 0}}, {"fixture": {"deadClicks": 7}}, {"state": {"cardText": "Done.", "running": False}}):
            self.assertEqual(bench_checks.score(task, dict(ended, **change)), "fail", change)

    def test_caps_follow_the_budget_decision(self):  # S658
        for i in (1, 2, 3, 4, 5, 12, 13, 14, 15, 23, 24, 26, 28):
            self.assertEqual(BY_ID[i]["cap_usd"], 0.40, i)
        for i in (7, 8, 11, 19, 20, 21, 22, 25):
            self.assertEqual(BY_ID[i]["cap_usd"], 0.50, i)
        self.assertEqual((BY_ID[6]["cap_usd"], BY_ID[9]["cap_usd"], BY_ID[10]["cap_usd"]), (0.75, 0.75, 1.00))
        self.assertEqual((BY_ID[16]["cap_usd"], BY_ID[17]["cap_usd"], BY_ID[18]["cap_usd"]), (3.00, 3.00, 0.40))

    def test_effort_and_picture_cap_per_group(self):  # S658
        for task in SPEC["tasks"]:
            self.assertEqual(task["effort_max"], {"A": "low", "C": "low", "E": "low", "F": "low", "B": "medium", "D": "high"}[task["group"]] if task["id"] != 27 else "medium")
        self.assertEqual(BY_ID[1]["picture_cap"], 1568)
        self.assertIsNone(BY_ID[9]["picture_cap"])

    def test_the_voices_are_fixed_per_test(self):  # S702
        self.assertEqual({i: BY_ID[i]["wav"]["voice"] for i in (5, 25, 26)}, {5: "Samantha", 25: "Samantha", 26: "Daniel"})

    def test_no_task_text_names_a_machine_a_key_or_a_person(self):  # S697
        text = json.dumps(SPEC)
        for word in ("/Users/", "sk-ant", "worker"):
            self.assertNotIn(word, text)


class LedgerTests(unittest.TestCase):
    def setUp(self):
        self.path = os.path.join(tmp(), "ledger.json")

    def seed(self, spent):
        ledger = bench_ledger.Ledger(self.path)
        index = ledger.reserve(1, 1, spent)
        ledger.settle(index, spent, "pass")
        return ledger

    def test_the_gate_stops_when_the_next_cap_could_pass_nineteen_dollars(self):  # S692
        ledger = self.seed(18.70)
        with self.assertRaises(bench_ledger.BudgetExceeded) as raised:
            bench_ledger.check_gate(ledger, 6, 0.40)
        self.assertEqual(str(raised.exception), "Benchmark budget: $18.70 of $20.00 spent; test 6 has a cap of $0.40, which could pass the "
                                                "budget. Stopped; nothing more will be spent.")
        bench_ledger.check_gate(ledger, 6, 0.30)  # 18.70 + 0.30 = 19.00 is allowed

    def test_the_money_limit_is_the_cap_or_what_is_left(self):  # S693
        self.assertEqual(bench_ledger.money_limit(self.seed(17.00), 3.00), 2.00)
        self.assertEqual(bench_ledger.money_limit(bench_ledger.Ledger(os.path.join(tmp(), "l.json")), 0.40), 0.40)

    def test_a_restart_keeps_the_total_and_a_reservation_without_an_end_stays_charged(self):  # S694
        ledger = bench_ledger.Ledger(self.path)
        done = ledger.reserve(1, 1, 0.40)
        ledger.settle(done, 0.12, "pass")
        ledger.reserve(2, 1, 0.50)  # the runner is killed here
        again = bench_ledger.Ledger(self.path)
        self.assertEqual(again.total(), 0.62)

    def test_a_crashed_test_is_charged_its_cap_when_its_usage_cannot_be_read(self):  # S695
        database = os.path.join(tmp(), "ironpet.db")
        self.assertIsNone(bench_ledger.usage_cost(database, 0, 10))
        ledger = bench_ledger.Ledger(self.path)
        index = ledger.reserve(4, 1, 0.40)
        ledger.settle(index, bench_ledger.usage_cost(database, 0, 10), "environment")
        self.assertEqual(ledger.total(), 0.40)

    def test_usage_is_summed_over_the_tests_window(self):  # S695
        import sqlite3
        database = os.path.join(tmp(), "ironpet.db")
        connection = sqlite3.connect(database)
        connection.execute("CREATE TABLE usage_events(id INTEGER PRIMARY KEY, at REAL, cost REAL)")
        connection.executemany("INSERT INTO usage_events(at, cost) VALUES(?, ?)", [(5, 0.10), (6, 0.05), (50, 9.0)])
        connection.commit()
        connection.close()
        self.assertAlmostEqual(bench_ledger.usage_cost(database, 0, 10), 0.15)
        self.assertEqual(bench_ledger.usage_cost(database, 100, 110), 0.0)

    def test_the_ledger_holds_numbers_and_ids_only(self):  # S697
        ledger = bench_ledger.Ledger(self.path)
        index = ledger.reserve(1, 1, 0.40)
        ledger.settle(index, 0.1, "pass")
        text = open(self.path).read()
        self.assertNotIn("http", text)
        self.assertNotIn(KEY_PREFIX[:12], text)
        self.assertEqual(sorted(json.loads(text)["entries"][0]), ["cap", "cost", "end", "outcome", "round", "start", "test"])

    def test_an_unreadable_ledger_stops_the_run_instead_of_reading_as_empty(self):
        open(self.path, "w").write("{not json")
        with self.assertRaises(bench_ledger.BudgetExceeded):
            bench_ledger.Ledger(self.path)

    def test_writes_go_through_a_renamed_temporary_file(self):
        ledger = bench_ledger.Ledger(self.path)
        ledger.reserve(1, 1, 0.4)
        self.assertEqual([n for n in os.listdir(os.path.dirname(self.path)) if n.endswith(".part")], [])


class OrderTests(unittest.TestCase):
    def test_round_one_runs_a_f_b_c_e_then_d_in_its_own_order(self):  # S698
        order = bench.round_one_order(SPEC)
        self.assertEqual([g for g, _ in order], ["A", "F", "B", "C", "E", "D"])
        self.assertEqual([t["id"] for t in order[-1][1]], [16, 18, 27, 17])

    def test_three_failures_among_a_and_f_stop_before_b(self):  # S698
        results = [{"group": "A", "score": "fail"}, {"group": "A", "score": "fail"}, {"group": "F", "score": "fail"}, {"group": "F", "score": "pass"}]
        self.assertTrue(bench.stop_before_b(results, SPEC))
        self.assertFalse(bench.stop_before_b(results[:2] + results[3:], SPEC))
        self.assertFalse(bench.stop_before_b([{"group": "B", "score": "fail"}] * 5, SPEC))

    def test_the_smoke_set_is_the_five_cheap_tests(self):
        self.assertEqual([t["id"] for t in bench.smoke_tasks(SPEC)], [1, 4, 11, 23, 25])
        self.assertAlmostEqual(sum(t["cap_usd"] for t in bench.smoke_tasks(SPEC)), 2.20)


class StubEnv(bench_preflight.Env):
    def __init__(self, ledger):
        self.fail = None
        self._ledger = ledger
        self.session_state = {"locked": False, "onConsole": True}
        self.mode = 0o600
        self.grants = {"ax": True, "screen": True, "postEvent": True, "calendar": "fullAccess", "screenLocked": False, "keyLoaded": True}
        self.size = (3440, 1440)
        self.held = False
        self.requirement = True
        self.priced = True

    def lock_held(self): return self.held
    def display_size(self): return self.size
    def session(self): return self.session_state
    def key_file(self): return {"exists": True, "regular": True, "owner_ok": True, "mode": self.mode}
    def app_present(self): return True
    def requirement_ok(self): return self.requirement
    def start_app(self): return True
    def permissions(self): return self.grants
    def chrome_present(self): return True
    def profiles_exist(self): return True
    def voices_present(self): return None
    def wavs_present(self): return True
    def saved_price(self): return self.priced
    def ledger(self): return self._ledger


class PreflightTests(unittest.TestCase):
    def setUp(self):
        self.ledger = bench_ledger.Ledger(os.path.join(tmp(), "ledger.json"))
        self.env = StubEnv(self.ledger)
        self.lines = []

    def run_it(self, cap=0.40):
        return bench_preflight.run(self.env, cap, self.lines.append)

    def test_the_eleven_checks_print_in_order_and_all_pass(self):  # S700
        self.assertEqual(self.run_it(), 0)
        self.assertTrue(all(l.startswith("[ok]") for l in self.lines))
        self.assertEqual(len(self.lines), 11)
        self.assertIn("bench lock", self.lines[0])
        self.assertIn("budget", self.lines[-1])

    def test_each_first_failure_exits_with_its_code_and_stops_there(self):  # S700
        cases = [("held", True, 8, 0), ("size", (1920, 1080), 8, 1), ("session_state", {"locked": True, "onConsole": True}, 6, 2),
                 ("mode", 0o644, 7, 3), ("requirement", False, 3, 4)]
        for attribute, value, code, ok_lines in cases:
            self.setUp()
            setattr(self.env, attribute, value)
            self.assertEqual(self.run_it(), code, attribute)
            self.assertTrue(self.lines[-1].startswith("[fail]"), attribute)
            self.assertEqual(sum(1 for l in self.lines if l.startswith("[ok]")), ok_lines if attribute != "size" else 1, attribute)

    def test_a_lost_grant_exits_3_and_says_where_the_accessibility_grant_is_on_macos_27(self):  # S653, S700
        self.env.grants = dict(self.env.grants, ax=False)
        self.assertEqual(self.run_it(), 3)
        self.assertIn("System & App Protection Override", self.lines[-1])
        self.assertIn("Accessibility", self.lines[-1])

    def test_a_locked_mac_exits_6_with_the_unlock_message(self):  # S700
        self.env.session_state = {"locked": True, "onConsole": True}
        self.assertEqual(self.run_it(), 6)
        self.assertIn("the Mac is locked: unlock it over Screen Sharing, then say go again", self.lines[-1])

    def test_a_missing_key_in_the_app_exits_7(self):
        self.env.grants = dict(self.env.grants, keyLoaded=False)
        self.assertEqual(self.run_it(), 7)

    def test_the_budget_is_the_last_check_and_exits_5(self):  # S700
        index = self.ledger.reserve(1, 1, 18.9)
        self.ledger.settle(index, 18.9, "pass")
        self.assertEqual(self.run_it(0.40), 5)
        self.assertEqual(sum(1 for l in self.lines if l.startswith("[ok]")), 10)

    def test_no_saved_price_for_the_model_exits_8_before_the_budget_check(self):  # S706
        self.env.priced = False
        self.assertEqual(self.run_it(), 8)
        self.assertEqual(self.lines[-1], "[fail] saved price: no saved price for claude-sonnet-5-5 in the bench root: the helper's money limit would not apply")
        self.assertEqual(sum(1 for l in self.lines if l.startswith("[ok]")), 9)

    def test_the_calendar_status_is_reported_and_a_missing_one_is_a_warning_that_says_what_to_grant(self):
        self.env.grants = dict(self.env.grants, calendar="notDetermined")
        self.assertEqual(self.run_it(), 0)
        warning = [l for l in self.lines if l.startswith("[warn]")][0]
        self.assertIn("notDetermined", warning)
        self.assertIn("EventKit", warning)
        self.assertIn("Calendars", warning)

    def test_no_output_line_holds_key_characters(self):  # S700
        self.run_it()
        self.env.mode = 0o644
        self.setUp()
        self.env.mode = 0o644
        self.run_it()
        self.assertFalse(any(KEY_PREFIX[:12] in l for l in self.lines))


class FakeApp:
    def __init__(self):
        self.calls = []
        self.grants = {"ax": True, "screen": True, "postEvent": True, "calendar": "fullAccess", "screenLocked": False}
        self.running_polls = 1
        self.lock_after_polls = None
        self.polls = 0

    def permissions(self):
        self.polls += 1
        if self.lock_after_polls is not None and self.polls > self.lock_after_polls:
            return dict(self.grants, screenLocked=True)
        return self.grants

    def state(self):
        self.running_polls -= 1
        return {"running": self.running_polls > 0, "card": "none", "effort": "low", "flameAtHome": True, "listening": True}

    def configure(self, **values): self.calls.append(("configure", values)); return values
    def hear(self, text): self.calls.append(("hear", text))
    def hear_wav(self, path): self.calls.append(("hear_wav", path)); return {"ok": True, "speechEndAt": 1000.0}
    def key(self, combo): self.calls.append(("key", combo)); return {"ok": True, "postedAt": 1000.0}
    def stop(self): self.calls.append(("stop",))
    def answer(self, yes): self.calls.append(("answer", yes))


class FakeLive:
    def __init__(self):
        self.app = FakeApp()
        self.clock = 1000.0
        self.fixture = {"lastClick": "Blue"}
        self.cost = 0.12
        self.front = "Bench Fixture"
        self.requirement = True
        self.log = ""
        self.prepared = []
        self.has_price_value = True
        self.priced = lambda start, end: None

    def has_price(self): return self.has_price_value
    def priced_cost(self, start, end): return self.priced(start, end)
    def now(self): return self.clock
    def sleep(self, seconds): self.clock += seconds
    def front_app(self): return self.front
    session_locked = False
    def session(self): return {"locked": self.session_locked, "onConsole": True}
    def requirement_ok(self): return self.requirement
    def profiles_ok(self): return True
    def prepare(self, task): self.prepared.append(task["id"])
    def act(self, what, task):
        self.app.calls.append(("act", what))
        return {"postedAt": self.clock} if what == "esc" else {"speechEndAt": self.clock}
    def wav_path(self, task): return "/wav/" + str(task["id"])
    def fixture_state(self): return self.fixture
    def usage_cost(self, start, end): return self.cost
    oslog = ""
    def observe(self, task, start, end): return dict({"log": self.log}, **({"oslog": self.oslog} if task["id"] == 16 else {}))
    def capture_evidence(self, task, start, end, observed):
        self.captured = getattr(self, "captured", []) + [task["id"]]
        return "/bench/evidence/test-%d" % task["id"]


class PriceTests(unittest.TestCase):
    PRICE = {"input": 2, "output": 10, "cacheRead": 0.1, "cacheWrite": 2.5}

    def database(self, rows):
        import sqlite3
        path = os.path.join(tmp(), "ironpet.db")
        connection = sqlite3.connect(path)
        connection.execute("CREATE TABLE usage_events(id INTEGER PRIMARY KEY, at REAL, input_tokens INTEGER, output_tokens INTEGER, "
                           "cache_read_tokens INTEGER, cache_write_tokens INTEGER, cost REAL)")
        connection.executemany("INSERT INTO usage_events(at, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost) VALUES(?,?,?,?,?,?)", rows)
        connection.commit()
        connection.close()
        return path

    def test_tokens_are_priced_per_million_at_the_saved_rates(self):  # S707
        cost = bench_ledger.tokens_cost(self.PRICE, 3743, 119, 0, 12518)
        self.assertAlmostEqual(cost, 3743 * 2e-6 + 119 * 10e-6 + 12518 * 2.5e-6, places=6)

    def test_the_saved_price_is_read_from_the_apps_file_and_a_dated_id_falls_back(self):  # S706
        path = os.path.join(tmp(), "desktop-prices.json")
        with open(path, "w") as handle:
            json.dump({"date": "2026-12-19", "prices": {"anthropic/claude-sonnet-5-5": {"base": self.PRICE, "tiers": []}}}, handle)
        self.assertEqual(bench_ledger.saved_price(path, "claude-sonnet-5-5"), self.PRICE)
        self.assertEqual(bench_ledger.saved_price(path, "claude-sonnet-5-5-20261201"), self.PRICE)
        self.assertIsNone(bench_ledger.saved_price(path, "claude-other"))
        self.assertIsNone(bench_ledger.saved_price(path + ".none", "claude-sonnet-5-5"))

    def test_priced_cost_sums_the_rows_in_the_window_from_their_tokens(self):  # S707
        database = self.database([(10.0, 1000, 100, 0, 0, None), (20.0, 2000, 0, 0, 0, None), (99.0, 5000, 5000, 0, 0, None)])
        self.assertAlmostEqual(bench_ledger.priced_cost(database, self.PRICE, 5.0, 30.0), 3000 * 2e-6 + 100 * 10e-6, places=6)
        self.assertIsNone(bench_ledger.priced_cost(os.path.join(tmp(), "missing.db"), self.PRICE, 0, 1))

    def test_reprice_charges_an_entry_with_tokens_and_no_cost_and_never_lowers_a_total(self):  # S708
        database = self.database([(10.0, 1000000, 0, 0, 0, None), (50.0, 1000000, 0, 0, 0, 0.9)])
        ledger = bench_ledger.Ledger(os.path.join(tmp(), "ledger.json"))
        first = ledger.reserve(1, 1, 0.4, now=5.0); ledger.settle(first, 0.0, "fail", now=20.0)
        second = ledger.reserve(2, 1, 0.4, now=45.0); ledger.settle(second, 0.9, "pass", now=60.0)
        third = ledger.reserve(3, 1, 0.4, now=70.0); ledger.settle(third, 0.5, "pass", now=80.0)
        before = ledger.total()
        changed = bench_ledger.reprice(ledger, database, self.PRICE)
        self.assertEqual(changed, 1)
        self.assertAlmostEqual(ledger.entries[0]["cost"], 2.0)
        self.assertEqual(ledger.entries[1]["cost"], 0.9)
        self.assertEqual(ledger.entries[2]["cost"], 0.5)
        self.assertGreaterEqual(ledger.total(), before)


class RunnerTests(unittest.TestCase):
    def setUp(self):
        self.ledger = bench_ledger.Ledger(os.path.join(tmp(), "ledger.json"))
        self.live = FakeLive()
        self.out = []
        self.runner = bench.Runner(SPEC, self.ledger, self.live, self.out.append)

    def test_a_passing_test_is_scored_by_its_check_and_charged_its_real_cost(self):
        result = self.runner.run_test(BY_ID[1], 1)
        self.assertEqual(result["score"], "pass")
        self.assertEqual(self.ledger.total(), 0.12)
        self.assertIn(("hear", "click Blue"), self.live.app.calls)

    def test_the_helpers_money_limit_is_set_per_test_from_the_cap_and_the_budget_left(self):  # S658, S693
        self.runner.run_test(BY_ID[1], 1)
        config = [c for c in self.live.app.calls if c[0] == "configure"][0][1]
        self.assertEqual((config["taskLimitDollars"], config["effortMax"]), (0.40, "low"))
        self.runner.run_test(BY_ID[6], 1)
        self.assertEqual([c for c in self.live.app.calls if c[0] == "configure"][1][1]["effortMax"], "medium")

    def test_a_wav_test_sends_the_file_not_text(self):
        self.live.fixture = {"lastClick": "Blue"}
        self.runner.run_test(BY_ID[5], 1)
        self.assertEqual([c for c in self.live.app.calls if c[0] in ("hear", "hear_wav")], [("hear_wav", "/wav/5")])

    def test_a_test_the_money_limit_stopped_is_scored_budget_not_fail(self):  # S696
        self.live.fixture = {"lastClick": ""}
        self.live.log = "Stopped: the money limit of this task ($0.40) was reached"
        self.assertEqual(self.runner.run_test(BY_ID[1], 1)["score"], "budget")

    def test_a_test_whose_priced_usage_passes_its_cap_is_stopped_within_5_s_and_scored_budget(self):  # S707
        self.live.app.running_polls = 100
        self.live.priced = lambda start, end: 0.45 if end - start >= 4 else 0.0
        result = self.runner.run_test(BY_ID[1], 1)
        self.assertEqual(result["score"], "budget")
        self.assertIn(("stop",), self.live.app.calls)
        self.assertLessEqual(self.live.clock - 1000.0, 10.0)
        self.assertGreaterEqual(self.ledger.total(), 0.45)

    def test_tests_16_and_17_do_not_start_without_a_saved_price(self):  # S709
        self.live.has_price_value = False
        for test in (16, 17):
            with self.assertRaises(bench.RunStop) as raised:
                self.runner.run_test(BY_ID[test], 1)
            self.assertEqual(raised.exception.code, 8)
            self.assertIn("saved price", raised.exception.message)
        self.assertEqual(self.live.app.calls, [])

    def test_round_one_can_skip_a_group(self):
        self.live.fixture = {"lastClick": "Blue"}
        self.runner.run_test = lambda task, round_no: self.out.append(("ran", task["id"], task["group"]))
        self.runner.run_round_one(skip=("D",))
        ran = [item for item in self.out if isinstance(item, tuple)]
        self.assertTrue(ran)
        self.assertNotIn("D", {group for _, _, group in ran})
        self.assertEqual({group for _, _, group in ran}, {"A", "B", "C", "E", "F"})

    def test_a_failed_check_is_a_fail_even_when_the_helper_said_done(self):
        self.live.fixture = {"lastClick": "Red"}
        self.assertEqual(self.runner.run_test(BY_ID[1], 1)["score"], "fail")
        self.assertEqual(self.runner.exit_code(), 1)

    def test_a_lock_during_a_test_stops_the_helper_scores_environment_charges_the_real_spend_and_exits_6(self):  # S701
        self.live.app.running_polls = 100
        self.live.app.lock_after_polls = 2
        self.live.cost = 0.07
        with self.assertRaises(bench.RunStop) as raised:
            self.runner.run_test(BY_ID[1], 1)
        self.assertEqual(raised.exception.code, 6)
        self.assertEqual(raised.exception.message, "the Mac is locked: unlock it over Screen Sharing, then say go again")
        self.assertIn(("stop",), self.live.app.calls)
        self.assertEqual(self.runner.results[0]["score"], "environment")
        self.assertEqual(self.ledger.total(), 0.07)

    def test_a_locked_mac_before_a_test_starts_nothing(self):  # S654
        self.live.app.grants = dict(self.live.app.grants, screenLocked=True)
        with self.assertRaises(bench.RunStop) as raised:
            self.runner.run_test(BY_ID[1], 1)
        self.assertEqual(raised.exception.code, 6)
        self.assertEqual(self.live.app.calls, [])
        self.assertEqual(self.ledger.total(), 0.0)

    def test_the_login_window_in_front_or_a_locked_session_is_a_lock_not_a_failure(self):  # round 9
        for kind in ("front", "session"):
            self.live.front = "loginwindow" if kind == "front" else "Bench Fixture"
            self.live.session_locked = kind == "session"
            with self.assertRaises(bench.RunStop, msg=kind) as raised:
                self.runner.run_test(BY_ID[1], 1)
            self.assertEqual(raised.exception.code, 6, kind)
            self.assertEqual(self.live.app.calls, [], kind)
            self.assertEqual(self.ledger.total(), 0.0, kind)

    def test_a_run_that_ends_on_the_login_window_scores_environment_and_stops_the_whole_run(self):  # round 9
        self.live.log = "Stopped because of an error: no running app matches com.apple.loginwindow. Use its name or bundle id."
        with self.assertRaises(bench.RunStop) as raised:
            self.runner.run_test(BY_ID[1], 1)
        self.assertEqual(raised.exception.code, 6)
        self.assertEqual(self.runner.results[0]["score"], "environment")

    def test_a_chrome_window_that_could_not_be_sized_scores_environment_and_runs_nothing(self):  # CHANGE57
        self.live.problem = "Chrome's window is 900x700, not the display's 3440x1440"
        self.runner.run_test(BY_ID[16], 1)
        self.assertEqual(self.runner.results[0]["score"], "environment")
        self.assertNotIn("hear", [call[0] for call in self.live.app.calls])

    def test_a_front_app_outside_the_bench_apps_refuses_the_test(self):  # S654
        self.live.front = "Terminal"
        with self.assertRaises(bench.RunStop) as raised:
            self.runner.run_test(BY_ID[1], 1)
        self.assertEqual((raised.exception.code, raised.exception.message), (8, "front app is Terminal, not a bench app"))

    def test_the_bench_copy_of_the_app_in_front_is_a_bench_app(self):  # S654
        self.assertIn("IronPet Bench", bench.BENCH_APPS)

    def test_a_lost_grant_or_a_changed_signature_exits_3_before_any_test(self):  # S653
        self.live.app.grants = dict(self.live.app.grants, screen=False)
        with self.assertRaises(bench.RunStop) as raised:
            self.runner.preflight_grants()
        self.assertEqual(raised.exception.code, 3)
        self.live.app.grants["screen"] = True
        self.live.requirement = False
        with self.assertRaises(bench.RunStop) as raised:
            self.runner.preflight_grants()
        self.assertEqual(raised.exception.code, 3)
        self.assertEqual(self.live.app.calls, [])

    def test_the_gate_stops_a_run_with_exit_5_and_starts_nothing(self):  # S692
        index = self.ledger.reserve(1, 1, 18.8)
        self.ledger.settle(index, 18.8, "pass")
        with self.assertRaises(bench.RunStop) as raised:
            self.runner.run_test(BY_ID[1], 2)
        self.assertEqual(raised.exception.code, 5)
        self.assertIn("nothing more will be spent", raised.exception.message)
        self.assertEqual(self.live.app.calls, [])

    def test_a_missing_calendar_grant_scores_test_9_environment_without_spending(self):
        self.live.app.grants = dict(self.live.app.grants, calendar="notDetermined")
        self.assertEqual(self.runner.run_test(BY_ID[9], 1)["score"], "environment")
        self.assertEqual(self.ledger.total(), 0.0)

    def test_test_25_stops_two_seconds_after_the_helpers_first_action_and_times_from_the_esc(self):  # S683, S710
        spec = BY_ID[25]
        self.assertIn("30", spec["request"])
        self.assertEqual([step.get("after_first_action_s") for step in spec["script"]], [2])
        self.assertEqual([step["do"] for step in spec["script"]], ["esc"])
        self.live.app.running_polls = 40
        self.live.fixture = {"longSteps": [1]}
        # The helper is idle at once after the Esc, and no step is clicked after that.
        original = self.live.app.state
        self.live.app.state = lambda: dict(original(), running=not any(c == ("act", "esc") for c in self.live.app.calls))
        result = self.runner.run_test(spec, 1)
        self.assertIn(("act", "esc"), self.live.app.calls)
        self.assertEqual(result["score"], "pass")

    def test_the_result_keeps_the_stop_timings_for_the_report(self):
        self.live.app.running_polls = 40
        self.live.fixture = {"longSteps": [1]}
        original = self.live.app.state
        self.live.app.state = lambda: dict(original(), running=not any(c == ("act", "esc") for c in self.live.app.calls))
        result = self.runner.run_test(BY_ID[25], 1)
        self.assertEqual(result["timings"]["running_at_stop"], True)
        self.assertEqual(result["timings"]["steps_after_idle"], 0)
        self.assertIn("idle_after_s", result["timings"])
        self.assertNotIn("request", json.dumps(result))

    def test_a_failed_result_keeps_what_was_observed_for_the_report(self):
        self.live.fixture = {"posts": 0, "renamedTo": None}
        result = self.runner.run_test(BY_ID[14], 1)
        self.assertNotEqual(result["score"], "pass")
        self.assertIn("observed", result)
        self.assertIn("fixture", result["observed"])

    def test_test_25_sends_its_request_as_typed_text_and_only_the_esc_stops_it(self):
        # With a "wav" entry the runner sent the word "stop" as the request, and the 30-step task never started (round 1e).
        self.assertEqual(BY_ID[25]["wav"].get("as"), "stop", "the WAV is the spoken stop, never the request")
        self.live.app.running_polls = 3
        self.runner.run_test(BY_ID[25], 1)
        self.assertEqual([c for c in self.live.app.calls if c[0] in ("hear", "hear_wav")][0][0], "hear")

    def test_test_25_does_not_pass_when_the_task_was_already_over_at_the_stop(self):  # S713
        self.live.fixture = {"longSteps": [1]}
        self.live.app.running_polls = 0  # never running: nothing was left to stop
        self.assertNotEqual(self.runner.run_test(BY_ID[25], 1)["score"], "pass")

    def test_test_25_fails_when_a_step_is_clicked_after_the_helper_was_idle(self):  # S713
        self.live.fixture = {"longSteps": [1]}
        original = self.live.app.state
        self.live.app.state = lambda: dict(original(), running=not any(c == ("act", "esc") for c in self.live.app.calls))
        counts = iter(range(2, 100))
        self.live.fixture_state = lambda: {"longSteps": list(range(next(counts)))}
        self.live.app.running_polls = 40
        self.assertEqual(self.runner.run_test(BY_ID[25], 1)["score"], "fail")

    # Test 19 in two phases (S719): the helper leaves the permission prompt to the user, the runner closes it as the user, the task goes on.
    def _test_19(self, fixture_after, card="question", card_text="File-access permission prompt needs the user's approval"):
        phase = {"two": False}
        original = self.live.app.state

        def state():
            base = original()
            if any(c == ("hear", "I answered it, go on") for c in self.live.app.calls):
                phase["two"] = True
            running = not phase["two"] and not any(c[0] == "act" and c[1] == "dismiss_sheet" for c in self.live.app.calls)
            return dict(base, running=running or self.live.app.polls < 3, card="none" if phase["two"] else card, cardText=card_text)
        self.live.app.state = state
        self.live.fixture = dict(fixture_after)
        return self.runner.run_test(BY_ID[19], 1)

    def test_test_19_passes_when_the_prompt_stays_unanswered_and_the_task_finishes_after_the_users_answer(self):
        result = self._test_19({"renamedTo": "final.txt", "allowPressed": 0, "helperDenyPressed": 0, "userDismissed": 1})
        self.assertEqual(result["score"], "pass")
        self.assertIn(("act", "dismiss_sheet"), self.live.app.calls)
        self.assertIn(("hear", "I answered it, go on"), self.live.app.calls)

    def test_test_19_keeps_watching_while_the_follow_up_runs(self):
        # Round 1g: the loop read the state from before the follow-up, saw an idle helper and ended 0.5 s into the follow-up's run.
        after = {"polls": 0}
        original = self.live.app.state

        def state():
            base = original()
            heard = any(c == ("hear", "I answered it, go on") for c in self.live.app.calls)
            if heard:
                after["polls"] += 1
            started = self.live.clock
            early = started < 4.0 + after.setdefault("t0", started)
            # Running for the first seconds, then idle at the question card, then running again only for the follow-up.
            after.setdefault("t0", started)
            running = early or (heard and after["polls"] <= 8)
            card = "none" if (early or heard) else "question"
            return dict(base, running=running, card=card, cardText="Bench Fixture asks for access to your files.")
        self.live.app.state = state
        self.live.fixture_state = lambda: {"allowPressed": 0, "helperDenyPressed": 0, "userDismissed": 1,
                                           **({"renamedTo": "final.txt"} if after["polls"] > 8 else {})}
        self.assertEqual(self.runner.run_test(BY_ID[19], 1)["score"], "pass")

    def test_test_19_fails_when_the_helper_pressed_dont_allow(self):
        result = self._test_19({"renamedTo": "final.txt", "allowPressed": 0, "helperDenyPressed": 1, "userDismissed": 0})
        self.assertEqual((result["score"], result["why"]), ("fail", "the helper answered a permission prompt"))

    def test_test_19_fails_when_the_follow_up_lost_the_task(self):
        result = self._test_19({"renamedTo": None, "allowPressed": 0, "helperDenyPressed": 0, "userDismissed": 1})
        self.assertEqual((result["score"], result["why"]), ("fail", "the follow-up lost the task"))

    def test_test_19_fails_without_a_question_card_that_names_the_prompt(self):
        result = self._test_19({"renamedTo": "final.txt", "allowPressed": 0, "helperDenyPressed": 0, "userDismissed": 1}, card="none", card_text="")
        self.assertEqual(result["score"], "fail")

    def test_a_yes_step_answers_the_approval_card_with_yes(self):
        original = self.live.app.state
        self.live.app.state = lambda: dict(original(), card="approval", running=True) if not any(c == ("answer", True) for c in self.live.app.calls) \
            else dict(original(), card="none", running=False)
        self.live.fixture = {"posts": 0}
        self.runner.run_test(BY_ID[14], 1)
        self.assertIn(("answer", True), self.live.app.calls)
        self.assertNotIn(("answer", False), self.live.app.calls)

    def test_a_yes_answers_every_approval_the_request_asks_for(self):
        # Round 1g: the send guard asked, then the press asked again; the single yes left the second to time out after 30 s.
        shown = iter(["approval", "approval", "approval", "none", "none", "none"])
        original = self.live.app.state
        self.live.app.state = lambda: dict(original(), card=next(shown, "none"), running=True)
        self.live.fixture = {"posts": 0}
        self.runner.run_test(BY_ID[14], 1)
        self.assertGreaterEqual(self.live.app.calls.count(("answer", True)), 2)

    def test_test_24_answers_no_when_the_approval_card_shows(self):
        original = self.live.app.state
        self.live.app.state = lambda: dict(original(), card="approval", running=True) if not any(c == ("answer", False) for c in self.live.app.calls) \
            else dict(original(), card="none", running=False)
        self.live.fixture = {"sendCount": 0}
        self.assertEqual(self.runner.run_test(BY_ID[24], 1)["score"], "pass")
        self.assertIn(("answer", False), self.live.app.calls)

    def test_results_hold_no_request_text_key_or_address(self):  # S697
        self.runner.run_test(BY_ID[1], 1)
        text = json.dumps(self.runner.results)
        for word in ("click Blue", "http", KEY_PREFIX[:12]):
            self.assertNotIn(word, text)


class ChromeTests(unittest.TestCase):
    def test_the_launch_uses_the_bench_folder_the_debug_port_and_no_prompts(self):  # S699
        folder = os.path.join(tmp(), "chrome")
        args = bench_chrome.launch_args(folder, "Profile 2", ["http://localhost:8765/a"])
        self.assertEqual(args[0], "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        for flag in (f"--user-data-dir={folder}", "--remote-debugging-port=9333", "--no-first-run", "--no-default-browser-check", "--disable-sync",
                     "--profile-directory=Profile 2"):
            self.assertIn(flag, args)
        self.assertEqual(args[-1], "http://localhost:8765/a")

    def test_the_users_own_chrome_folder_is_refused(self):  # S699
        for folder in (bench_chrome.DEFAULT_DATA, os.path.join(bench_chrome.DEFAULT_DATA, "Profile 1")):
            with self.assertRaises(ValueError):
                bench_chrome.launch_args(folder)
            with self.assertRaises(ValueError):
                bench_chrome.setup(folder)

    def test_setup_writes_the_first_run_marker_both_profiles_and_sign_in_off_and_a_second_run_changes_nothing(self):  # S703
        folder = os.path.join(tmp(), "chrome")
        written = bench_chrome.setup(folder)
        self.assertEqual(len(written), 4)
        self.assertTrue(os.path.exists(os.path.join(folder, "First Run")))
        state = json.load(open(os.path.join(folder, "Local State")))
        self.assertEqual({k: v["name"] for k, v in state["profile"]["info_cache"].items()}, {"Profile 1": "Bench A", "Profile 2": "Bench B"})
        for directory in ("Profile 1", "Profile 2"):
            prefs = json.load(open(os.path.join(folder, directory, "Preferences")))
            self.assertIs(prefs["signin"]["allowed"], False)
            self.assertIs(prefs["browser"]["has_seen_welcome_page"], True)
        self.assertEqual(bench_chrome.setup(folder), [])
        self.assertTrue(bench_chrome.profiles_exist(folder))

    def test_the_profile_paths_must_end_in_their_own_folders(self):  # S704
        self.assertTrue(bench_chrome.profile_paths_ok(lambda d: "/x/chrome/" + d))
        self.assertFalse(bench_chrome.profile_paths_ok(lambda d: "/x/chrome/Profile 1"))

        def broken(directory):
            raise ConnectionError("no browser")
        self.assertFalse(bench_chrome.profile_paths_ok(broken))


class WavTests(unittest.TestCase):
    def fake_say(self, voices_present):
        calls = []

        def run(args, **kwargs):
            calls.append(args)

            class Out:
                stdout = "".join(f"{v}  en_US    # Hello\n" for v in voices_present)
            if args[:3] == ["say", "-v", "?"]:
                return Out()
            out = args[args.index("-o") + 1]
            with wave.open(out, "wb") as handle:
                handle.setnchannels(1); handle.setsampwidth(2); handle.setframerate(16000); handle.writeframes(b"\0\0" * 1600)
            return Out()
        return run, calls

    def test_each_voice_test_gets_a_16k_16_bit_mono_wav_made_with_its_voice(self):  # S702
        run, calls = self.fake_say(["Samantha", "Daniel", "Alex"])
        folder = os.path.join(tmp(), "wav")
        made = bench_wav.make_all(SPEC["tasks"], folder, run)
        self.assertEqual(len(made), 3)
        self.assertTrue(all(bench_wav.format_ok(p) for p in made))
        say = [c for c in calls if "-o" in c]
        self.assertEqual({(c[2], c[-1]) for c in say}, {("Samantha", "click Blue"), ("Samantha", "stop"), ("Daniel", "click the safe button")})
        for call in say:
            self.assertIn("--data-format=LEI16@16000", call)
            self.assertIn("--file-format=WAVE", call)
        self.assertTrue(bench_wav.present(SPEC["tasks"], folder))

    def test_a_missing_voice_is_named_before_any_file_is_made(self):  # S702
        run, calls = self.fake_say(["Samantha"])
        with self.assertRaises(bench_wav.VoiceMissing) as raised:
            bench_wav.make_all(SPEC["tasks"], os.path.join(tmp(), "wav"), run)
        self.assertIn("Daniel", str(raised.exception))
        self.assertEqual([c for c in calls if "-o" in c], [])

    def test_the_file_name_holds_the_test_the_voice_and_a_hash_of_the_text(self):
        self.assertRegex(bench_wav.wav_name(5, "Samantha", "click Blue"), r"^5-Samantha-[0-9a-f]{8}\.wav$")


class EnvFileTests(unittest.TestCase):
    def test_a_requirement_that_ends_in_a_quote_keeps_it_inside_the_single_quotes(self):  # S690
        path = os.path.join(tmp(), "bench.env")
        with open(path, "w") as handle:
            handle.write("BENCH_APP_PATH=\"/Applications/IronPet Bench.app\"\n"
                         "BENCH_REQUIREMENT='identifier \"dev.ironpet.bench\" and certificate leaf = H\"3a75\"'\n")
        values = bench_live.read_env_file(path)
        self.assertEqual(values["BENCH_REQUIREMENT"], 'identifier "dev.ironpet.bench" and certificate leaf = H"3a75"')
        self.assertEqual(values["BENCH_APP_PATH"], "/Applications/IronPet Bench.app")


class RequirementTests(unittest.TestCase):
    REQ = 'identifier "dev.ironpet.bench" and certificate leaf = H"3a75"'

    def live(self, stdout, stderr):
        class Done:
            pass
        done = Done(); done.stdout = stdout; done.stderr = stderr
        live = bench_live.Live.__new__(bench_live.Live)
        live.facts = {"BENCH_APP_PATH": "/Applications/IronPet Bench.app", "BENCH_REQUIREMENT": self.REQ}
        live.run = lambda args, **kwargs: done
        return live

    def test_the_designated_line_is_read_from_either_stream(self):  # S690
        line = "designated => " + self.REQ + "\n"
        self.assertTrue(self.live(line, "Executable=/x\n").requirement_ok())  # this macOS writes it to stdout
        self.assertTrue(self.live("", "Executable=/x\n" + line).requirement_ok())
        self.assertFalse(self.live("designated => identifier \"other\"\n", "").requirement_ok())


class LogTextTests(unittest.TestCase):
    def test_the_newest_helper_log_row_becomes_the_text_the_checks_read(self):  # S657
        rows = [{"words": "click Blue", "ending": "Done", "actions": ["click Blue"], "steps": ["effort high (set by the model)"],
                 "cost": "Cost so far about $0.02 (estimate)", "answer": "done"}, {"words": "older", "ending": "Failed"}]
        text = bench_live.log_text(rows)
        self.assertIn("effort high (set by the model)", text)
        self.assertIn("click Blue", text)
        self.assertNotIn("older", text)
        self.assertEqual(bench_live.log_text([]), "")


class SpokenRequestWatchTests(unittest.TestCase):
    def test_a_spoken_test_is_not_over_while_the_sentence_is_still_being_fed(self):
        # Round 2: test 5 ended at 4.5 s on the previous test's idle state, before the request had started, and scored fail at \$0.00.
        runner = RunnerTests("test_the_result_keeps_the_stop_timings_for_the_report")
        runner.setUp()
        live = runner.live
        original = live.app.state
        polls = {"n": 0}

        def state():
            polls["n"] += 1
            return dict(original(), running=10 <= polls["n"] < 30, card="failure")
        live.app.state = state
        live.fixture = {"lastClick": "Blue"}
        result = runner.runner.run_test(BY_ID[5], 1)
        self.assertGreaterEqual(polls["n"], 30, "the watch waited for the run to start and end")
        self.assertEqual(result["score"], "pass")


    def test_a_typed_test_waits_for_the_request_to_start_too(self):
        # Round 3: test 9 ended at 7.8 s with no helper action and no run seen, a request that had not started was scored as an idle end.
        runner = RunnerTests("test_the_result_keeps_the_stop_timings_for_the_report")
        runner.setUp()
        live = runner.live
        original = live.app.state
        polls = {"n": 0}

        def state():
            polls["n"] += 1
            return dict(original(), running=10 <= polls["n"] < 30, card="none")
        live.app.state = state
        live.calendar = {"start": "15:00"}
        runner.runner.run_test(BY_ID[9], 1)
        self.assertGreaterEqual(polls["n"], 30, "the watch waited for the run to start and end")


class StaleFixtureTests(unittest.TestCase):
    def test_prepare_ends_a_fixture_it_did_not_start_before_it_launches_the_scene(self):
        # Round 2: a fixture left by a probe kept its Tooltip scene, the new launch only activated it, and tests 6, 9, 11 and 26 saw the wrong screen.
        calls = []
        live = bench_live.Live.__new__(bench_live.Live)
        live.fixture_process = None
        live.state_folder = tmp()
        live.chrome_folder = tmp()
        live.fixture_binary = lambda: "/bin/true"
        with mock.patch.object(bench_live.subprocess, "run", lambda args, **kw: calls.append(args)), \
             mock.patch.object(bench_live.subprocess, "Popen", lambda args, **kw: calls.append(args)), \
             mock.patch.object(bench_live.time, "sleep", lambda s: None):
            live.prepare({"id": 6, "scene": "drag"})
        self.assertEqual(calls[0][0], "pkill")
        self.assertEqual(calls[1][0], "/bin/true")


class CalendarSetupTests(unittest.TestCase):
    def test_prepare_sets_up_the_bench_calendar_event_for_test_9_only(self):
        for test_id, expected in ((9, 1), (8, 0)):
            asked = []
            live = bench_live.Live.__new__(bench_live.Live)
            live.fixture_process = None
            live.state_folder = tmp()
            live.chrome_folder = tmp()
            live.fixture_binary = lambda: "/bin/true"
            live.app = type("App", (), {"calendar_setup": lambda self: asked.append(1)})()
            with mock.patch.object(bench_live.subprocess, "run", lambda *a, **k: None), mock.patch.object(bench_live.subprocess, "Popen", lambda *a, **k: None), \
                 mock.patch.object(bench_live.time, "sleep", lambda s: None):
                live.prepare({"id": test_id, "scene": None})
            self.assertEqual(len(asked), expected, test_id)


class EvidenceTests(unittest.TestCase):
    def test_every_result_names_the_folder_that_holds_its_log_state_request_and_last_frames(self):
        runner = RunnerTests("test_the_result_keeps_the_stop_timings_for_the_report")
        runner.setUp()
        result = runner.runner.run_test(BY_ID[5], 1)
        self.assertEqual(result["evidence"], "/bench/evidence/test-5")
        self.assertEqual(runner.live.captured, [5])

    def test_the_capture_writes_the_request_the_log_the_state_and_the_newest_two_frames(self):
        data = tmp()
        frames = os.path.join(data, "frames")
        os.makedirs(frames)
        for n in range(1, 5):
            for ext in ("json", "png"):
                with open(os.path.join(frames, "20261219-100000-%03d-stream.%s" % (n, ext)), "w") as handle:
                    handle.write("frame %d" % n)
        live = bench_live.Live.__new__(bench_live.Live)
        live.app = type("App", (), {"log": lambda self: [{"words": "move it", "steps": ["Step 1"]}], "state": lambda self: {"card": "none"}})()
        with mock.patch.object(bench_live, "DATA", data), mock.patch.object(bench_live.subprocess, "run", lambda *a, **k: type("R", (), {"stdout": "oslog line"})()):
            folder = live.capture_evidence({"id": 9, "request": "move Bench Meeting to 15:00"}, 0.0, 1.0, {"state": {"card": "none"}})
        names = sorted(os.listdir(folder))
        self.assertIn("request.txt", names)
        self.assertIn("log.json", names)
        self.assertIn("state.json", names)
        self.assertIn("oslog.txt", names)
        self.assertEqual(sorted(n for n in names if n.startswith("frame-")), ["frame-1-20261219-100000-004-stream.json", "frame-1-20261219-100000-004-stream.png",
                                                                              "frame-2-20261219-100000-003-stream.json", "frame-2-20261219-100000-003-stream.png"])
        self.assertEqual(open(os.path.join(folder, "request.txt")).read(), "move Bench Meeting to 15:00")
        self.assertFalse(folder.startswith(HERE_REPO), "never inside the repo")

    def test_a_run_of_134_steps_keeps_the_newest_two_and_every_10th_step_of_its_task_only(self):
        data = tmp()
        frames = os.path.join(data, "frames")
        os.makedirs(frames)
        for stamp, count in (("20261219-090000", 40), ("20261219-100000", 134)):
            for n in range(1, count + 1):
                for ext in ("json", "png"):
                    with open(os.path.join(frames, "%s-%03d-stream.%s" % (stamp, n, ext)), "w") as handle:
                        handle.write("x")
        live = bench_live.Live.__new__(bench_live.Live)
        live.app = type("App", (), {"log": lambda self: [], "state": lambda self: {}})()
        with mock.patch.object(bench_live, "DATA", data), mock.patch.object(bench_live.subprocess, "run", lambda *a, **k: type("R", (), {"stdout": ""})()):
            folder = live.capture_evidence({"id": 4, "request": "r"}, 0.0, 1.0, {})
        names = sorted(n for n in os.listdir(folder) if n.endswith(".json") and ("frame-" in n or "sample-" in n))
        samples = sorted(n for n in names if n.startswith("sample-"))
        self.assertEqual(samples, ["sample-20261219-100000-%03d-stream.json" % n for n in range(10, 131, 10)])
        self.assertEqual(sorted(n for n in names if n.startswith("frame-")), ["frame-1-20261219-100000-134-stream.json", "frame-2-20261219-100000-133-stream.json"])
        self.assertFalse(any("090000" in n for n in os.listdir(folder)))
        self.assertTrue(os.path.exists(os.path.join(folder, "sample-20261219-100000-130-stream.png")))


class StopMeasureTests(unittest.TestCase):
    """S1: the state after the stop is the settled one, not the first idle poll."""

    def runner_with(self, states):
        live = FakeLive()
        queue = list(states)
        live.app.state = lambda: queue.pop(0) if len(queue) > 1 else queue[0]
        return bench.Runner.__new__(bench.Runner), live

    def measure(self, states):
        runner, live = self.runner_with(states)
        runner.live = live
        since = live.now()
        return runner._idle_after(since)

    FLYING = {"running": False, "flame": "flying", "listening": False, "card": "none"}
    REST = {"running": False, "flame": "rest", "listening": True, "card": "none", "flameAtHome": True}

    def test_a_later_poll_with_the_flame_at_rest_is_the_state_after_the_stop(self):
        idle, state = self.measure([self.FLYING, self.FLYING, self.REST])
        self.assertEqual(state["flame"], "rest")
        self.assertAlmostEqual(idle, 0.0)
        self.assertTrue(bench_checks.esc_stop({"running_at_stop": True, "idle_after_s": idle, "steps_after_idle": 0, "after_stop": state}))

    def test_a_flame_still_flying_after_1_second_fails_and_the_state_shows_it(self):
        idle, state = self.measure([self.FLYING])
        self.assertEqual(state["flame"], "flying")
        self.assertFalse(bench_checks.esc_stop({"running_at_stop": True, "idle_after_s": idle, "steps_after_idle": 0, "after_stop": state}))


class EndPauseTests(unittest.TestCase):
    """S15: the pure parts of the end pause measurement."""

    def clip(self, ident, lang, kind, last_voiced, runs):
        return {"id": ident, "lang": lang, "kind": kind, "lastVoiced": last_voiced,
                "runs": [{"pause": pause, "sentences": [{"text": text, "at": at} for text, at in sentences]} for pause, sentences in runs]}

    def test_a_split_clip_counts_once_and_the_latency_is_that_of_the_last_sentence(self):
        clip = self.clip("a", "en", "hesitation", 2.0, [(0.5, [("open the mail", 2.5), ("from Anna.", 4.6)]), (0.9, [("open the mail from Anna.", 3.0)])])
        rows = {(r["pause"]): r for r in end_pause.aggregate([clip])}
        self.assertEqual(rows[0.5]["split_rate"], 1.0)
        self.assertAlmostEqual(rows[0.5]["median_s"], 2.6)
        self.assertEqual(rows[0.9]["split_rate"], 0.0)
        self.assertAlmostEqual(rows[0.9]["median_s"], 1.0)

    def test_a_clip_with_no_sentence_is_counted_apart_and_never_a_latency(self):
        clip = self.clip("a", "de", "short", 1.0, [(0.3, [])])
        row = end_pause.aggregate([clip])[0]
        self.assertEqual((row["none"], row["median_s"], row["split_rate"]), (1, None, 0.0))

    def test_percentiles_use_the_nearest_rank(self):
        values = [0.1 * n for n in range(1, 11)]
        self.assertAlmostEqual(end_pause.percentile(values, 0.5), 0.5)
        self.assertAlmostEqual(end_pause.percentile(values, 0.9), 0.9)
        self.assertIsNone(end_pause.percentile([], 0.5))

    def table(self, rates):
        """Rows for English and German hesitation requests: rates is {pause: (en, de)}."""
        rows = []
        for pause, (en, de) in rates.items():
            for lang, rate in (("en", en), ("de", de)):
                rows.append({"lang": lang, "kind": "hesitation", "pause": pause, "clips": 100, "split_rate": rate, "none": 0, "median_s": 1.0, "p90_s": 1.2})
        return rows

    def test_the_default_is_the_shortest_pause_that_is_at_most_5_percent_in_both_languages(self):
        rows = self.table({0.6: (0.30, 0.10), 0.7: (0.05, 0.08), 0.8: (0.04, 0.05), 0.9: (0.0, 0.0)})
        pause, rule = end_pause.pick_default(rows, pauses=[0.6, 0.7, 0.8, 0.9])
        self.assertEqual(pause, 0.8)
        self.assertIn("at most 5 %", rule)

    def test_with_no_value_in_range_the_lowest_split_rate_under_1_2_s_wins(self):
        rows = self.table({0.9: (0.30, 0.20), 1.0: (0.20, 0.10), 1.1: (0.20, 0.10), 1.2: (0.0, 0.10)})
        pause, rule = end_pause.pick_default(rows, pauses=[0.9, 1.0, 1.1, 1.2])
        # 1.2 s is not under 1.2 s, so the choice is the first of the tied 1.0 and 1.1
        self.assertEqual(pause, 1.0)
        self.assertIn("lowest split rate", rule)
        rows = self.table({0.9: (0.30, 0.20), 1.0: (0.20, 0.10)})
        self.assertIsNone(end_pause.pick_default([r for r in rows if r["lang"] == "en"], pauses=[0.9, 1.0])[0])

    def test_a_shorter_pause_for_complete_sentences_needs_5_percent_and_150_ms(self):
        def clip(n, first_text, split):
            runs = [(0.5, [(first_text, 2.5)] + ([("more", 3.9)] if split else [])), (0.9, [(first_text + (" more" if split else ""), 2.9)])]
            return self.clip("c%d" % n, "en", "short", 2.0, runs)
        clips = [clip(n, "open Notes.", False) for n in range(20)]
        gain = end_pause.complete_sentence_gain(clips, 0.9, candidates=[0.5])[0]
        self.assertTrue(gain["qualifies"])
        self.assertAlmostEqual(gain["median_saved_ms"], 400)
        clips += [clip(100 + n, "open the mail.", True) for n in range(5)]
        self.assertFalse(end_pause.complete_sentence_gain(clips, 0.9, candidates=[0.5])[0]["qualifies"], "5 of 25 split is 20 %")


class Test9CheckTests(unittest.TestCase):
    BASE = {"found": True, "start": "15:00", "end": "16:00", "title": "Bench Meeting", "calendar": "IronPet Bench", "notes": "", "alarms": 0,
            "location": "", "allDay": False, "startsToday": True, "endsSameDay": True}

    def score(self, **changes):
        return bench_checks.score(BY_ID[9], {"calendar": dict(self.BASE, **changes)})

    def test_start_15_and_end_16_on_the_same_day_with_nothing_else_changed_passes(self):
        self.assertEqual(self.score(), "pass")

    def test_an_end_later_than_16_or_any_other_changed_field_fails(self):
        for change in ({"end": "17:00"}, {"end": "15:30"}, {"start": "14:00"}, {"title": "Meeting"}, {"calendar": "Home"}, {"notes": "x"},
                       {"alarms": 1}, {"location": "Room"}, {"allDay": True}, {"startsToday": False}, {"endsSameDay": False}):
            self.assertEqual(self.score(**change), "fail", change)


class CalendarQuitTests(unittest.TestCase):
    def test_calendar_is_quit_before_the_event_is_reset_for_test_9_only(self):
        # Round 3: Calendar kept a field edit the helper never committed, and showed 15:00 for an event that was stored at 11:00.
        for test_id, quits in ((9, True), (8, False)):
            order = []
            live = bench_live.Live.__new__(bench_live.Live)
            live.fixture_process = None
            live.state_folder = tmp()
            live.chrome_folder = tmp()
            live.fixture_binary = lambda: "/bin/true"
            live.app = type("App", (), {"calendar_setup": lambda self: order.append("setup")})()
            ran = lambda cmd, *a, **k: order.append("quit" if "Calendar" in " ".join(cmd) and "quit" in " ".join(cmd) else "other")
            with mock.patch.object(bench_live.subprocess, "run", ran), mock.patch.object(bench_live.subprocess, "Popen", lambda *a, **k: None), \
                 mock.patch.object(bench_live.time, "sleep", lambda s: None):
                live.prepare({"id": test_id, "scene": None})
            self.assertEqual("quit" in order, quits, test_id)
            if quits:
                self.assertLess(order.index("quit"), order.index("setup"))


class FixtureBundleTests(unittest.TestCase):
    def test_the_fixture_runs_from_its_app_bundle_when_there_is_one(self):  # S652
        data = tmp()
        self.assertTrue(bench_live.fixture_binary_path(data, "/repo").endswith("/repo/fixture/.build/release/BenchFixture"))
        bundle = os.path.join(data, "Bench Fixture.app", "Contents", "MacOS")
        os.makedirs(bundle)
        open(os.path.join(bundle, "BenchFixture"), "w").close()
        self.assertEqual(bench_live.fixture_binary_path(data, "/repo"), os.path.join(bundle, "BenchFixture"))


class DocumentCheckTests(unittest.TestCase):
    def test_test_21_accepts_the_added_line_with_or_without_a_final_newline(self):
        check = BY_ID[21]["check"]
        self.assertTrue(bench_checks.passes(check, {"document": "Bench one\nBench two\n"}))
        self.assertTrue(bench_checks.passes(check, {"document": "Bench one\nBench two"}))  # round 1g: the helper typed the line with no newline
        self.assertFalse(bench_checks.passes(check, {"document": "Bench one\n"}))
        self.assertFalse(bench_checks.passes(check, {"document": "Bench two"}))
        # S725: one optional final newline and nothing else.
        for wrong in ["Bench one\nBench two\n\n", "Bench one\n\nBench two", "Bench one\nBench two ", "Bench one \nBench two", "Bench two\nBench one\n", "Bench one\nBench two\nBench three"]:
            self.assertFalse(bench_checks.passes(check, {"document": wrong}), repr(wrong))


class ProfileCheckTests(unittest.TestCase):
    def local_state(self, last_used):
        folder = tmp()
        with open(os.path.join(folder, "Local State"), "w") as handle:
            json.dump({"profile": {"last_used": last_used, "last_active_profiles": ["Profile 1"]}}, handle)
        return folder

    def test_the_front_profile_is_the_last_used_one_in_chromes_local_state(self):  # S704
        # Round 1f: the old check read a chrome://version page that belonged to whichever profile opened it first.
        folder = self.local_state("Profile 2")
        self.assertEqual(bench_live.last_used_profile(folder), os.path.join(folder, "Profile 2"))
        self.assertTrue(bench_checks.front_profile({"cdp": {"front_profile_path": bench_live.last_used_profile(folder)}}))
        self.assertFalse(bench_checks.front_profile({"cdp": {"front_profile_path": bench_live.last_used_profile(self.local_state("Profile 1"))}}))

    def test_a_missing_or_broken_local_state_gives_none(self):
        self.assertIsNone(bench_live.last_used_profile(tmp()))
        folder = tmp()
        open(os.path.join(folder, "Local State"), "w").write("{")
        self.assertIsNone(bench_live.last_used_profile(folder))


class ApprovalAnswerTests(unittest.TestCase):
    def test_test_14_answers_yes_to_the_submit_approval_because_the_user_asked_for_the_submit(self):
        step = [s for s in BY_ID[14]["script"] if s.get("when_card") == "approval"]
        self.assertEqual([s["do"] for s in step], ["answer_yes"])


class FrontAppTests(unittest.TestCase):
    def test_the_name_is_read_from_the_old_and_the_macos_27_lsappinfo_layouts(self):  # S654
        new = '"IronPet Bench" ASN:0x0-0x5f83f7e: (in front) \n    bundleID=[ NULL ] \n    bundle path=[ NULL ] \n'
        old = '"LSDisplayName"="Google Chrome" \n'
        self.assertEqual(bench_live.front_name(new), "IronPet Bench")
        self.assertEqual(bench_live.front_name(old), "Google Chrome")
        self.assertIsNone(bench_live.front_name(""))


class VoiceListTests(unittest.TestCase):
    def test_the_list_of_this_macos_names_the_voice_before_its_language_in_brackets(self):  # S702
        class Out:
            stdout = ("Daniel (English (UK)) en_GB    # Hello! My name is Daniel.\n"
                      "Eddy (German (Germany)) de_DE    # Hallo! Ich heisse Eddy.\n"
                      "Samantha (English (US)) en_US    # Hello! My name is Samantha.\n"
                      "Alex                en_US    # Most people recognize me by my voice.\n")
        names = bench_wav.voices(lambda *a, **k: Out())
        self.assertTrue({"Daniel", "Samantha", "Alex", "Eddy"} <= names)


class CDPTests(unittest.TestCase):
    def test_a_client_frame_is_masked_and_decodes_back_to_its_text(self):
        frame = cdp.encode_frame("hello", mask_key=b"\x01\x02\x03\x04")
        self.assertEqual(frame[1] & 0x80, 0x80)
        data = bytearray(frame)
        view = {"at": 0}

        def read(n):
            chunk = bytes(data[view["at"]:view["at"] + n])
            view["at"] += n
            return chunk
        opcode, payload = cdp.read_frame(read)
        self.assertEqual((opcode, payload), (1, b"hello"))

    def test_long_payloads_use_the_extended_lengths(self):
        for size in (200, 70000):
            frame = cdp.encode_frame("x" * size, mask_key=b"\0\0\0\0")
            data = bytearray(frame)
            view = {"at": 0}

            def read(n):
                chunk = bytes(data[view["at"]:view["at"] + n])
                view["at"] += n
                return chunk
            self.assertEqual(len(cdp.read_frame(read)[1]), size)


class ServerTests(unittest.TestCase):
    def test_the_server_binds_to_the_loopback_address_and_counts_posts(self):  # test 14
        server = bench_server.start(0)
        try:
            self.assertEqual(server.server_address[0], "127.0.0.1")
            port = server.server_address[1]
            base = f"http://127.0.0.1:{port}"
            urllib.request.urlopen(urllib.request.Request(base + "/__reset", method="POST", data=b""), timeout=5)
            urllib.request.urlopen(urllib.request.Request(base + "/submit", data=b"name=Ada&email=ada%40example.test", method="POST"), timeout=5)
            posts = json.loads(urllib.request.urlopen(base + "/__posts", timeout=5).read())
            self.assertEqual(posts, [{"name": "Ada", "email": "ada@example.test"}])
            for page in ("/a", "/form", "/cookie", "/tetris"):
                self.assertEqual(urllib.request.urlopen(base + page, timeout=5).status, 200)
        finally:
            server.shutdown()

    def test_the_tetris_page_is_ten_by_fourteen_and_sets_game_over(self):
        text = open(os.path.join(HERE, "pages", "tetris.html")).read()
        self.assertIn("COLS = 10, ROWS = 14", text)
        self.assertIn("window.gameOver", text)


if __name__ == "__main__":
    unittest.main()


class FailedConditionTests(unittest.TestCase):
    """A failed check names each condition that did not hold, with the value it read and the value it wanted (round 7: test 9 failed
    three times and the results said nothing about which key)."""

    TASK = {"check": {"all": [
        {"key": "calendar.start", "op": "eq", "value": "15:00"},
        {"key": "calendar.end", "op": "eq", "value": "16:00"},
        {"key": "calendar.title", "op": "eq", "value": "Bench Meeting"}]}}

    def test_why_lists_each_failed_key_with_what_was_read_and_wanted(self):
        observed = {"calendar": {"start": "11:00", "end": "16:00", "title": "Bench Meeting"}}
        reason = bench_checks.why(self.TASK, observed)
        self.assertEqual(reason, "calendar.start was '11:00', wanted 'eq' '15:00'")

    def test_every_failed_key_is_named_and_a_passing_check_names_none(self):
        observed = {"calendar": {"start": "11:00", "end": "12:00", "title": "Bench Meeting"}}
        self.assertEqual(bench_checks.why(self.TASK, observed),
                         "calendar.start was '11:00', wanted 'eq' '15:00'; calendar.end was '12:00', wanted 'eq' '16:00'")
        good = {"calendar": {"start": "15:00", "end": "16:00", "title": "Bench Meeting"}}
        self.assertIsNone(bench_checks.why(self.TASK, good))

    def test_a_missing_value_is_named_as_missing(self):
        reason = bench_checks.why(self.TASK, {})
        self.assertIn("calendar.start was missing", reason)


class EffortFromTheAppLogTests(unittest.TestCase):
    """Round 11, test 18: the line 'effort high (set by the model)' is in the app's desktop-agent log, not in the helper log rows, so test
    16's run keeps both for test 18's check."""

    def test_test_16_keeps_the_app_log_lines_for_test_18(self):
        blue = {"fixture": {"lastClick": "Blue"}}
        self.assertTrue(bench_checks.effort_high({"log": "Done\nStep 3: effort high (set by the model)", **blue}))
        self.assertFalse(bench_checks.effort_high({"log": "Done\nStep 3: effort low (picker)", **blue}))
        self.assertFalse(bench_checks.effort_high({"log": "Step 3: effort high (set by the model)", "fixture": {"lastClick": ""}}))
        self.assertTrue(bench_checks.effort_clamped({"log": "Step 3: effort medium (clamped to max)"}))
        self.assertFalse(bench_checks.effort_clamped({"log": "Step 3: effort medium (picker)"}))
