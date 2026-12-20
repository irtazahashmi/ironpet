#!/usr/bin/env python3
"""The helper benchmark runner (part BC). Standard library only.

It drives the bench copy of ironpet through its /test/desktop routes, scores each test by an independent check on the fixture's state file,
the page, the Calendar or the runner's local server, and keeps one budget ledger for every run. The helper's own `done` never decides a
test. See docs/desktop-helper-benchmark.md for how to build, grant, run and read it.

  bench.py --preflight           the checklist, no test runs
  bench.py --make-wavs           the spoken requests (say), once
  bench.py --setup-chrome        Chrome's data folder and the profiles Bench A and Bench B, once
  bench.py --check-recorded      the checks on the files in recorded/
  bench.py --round 1             a full pass in the fixed order
  bench.py --tests 6,9 --round 2 single tests (a rerun after a fix); --smoke adds the smoke set

Exit codes: 0 all passed, 1 test failures, 2 usage, 3 lost grant or a different signature, 4 the keychain is locked (from the build script),
5 the budget, 6 the Mac is locked, 7 the key file is missing, not mode 600, or rejected by the API, 8 another environment problem.
"""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench_checks  # noqa: E402
import bench_ledger  # noqa: E402
import bench_preflight  # noqa: E402
from bench_preflight import (EXIT_ENVIRONMENT, EXIT_FAILED, EXIT_GRANT, EXIT_LOCKED, EXIT_OK, EXIT_USAGE, EXIT_BUDGET,  # noqa: E402,F401
                             LOCK_MESSAGE, GRANT_MESSAGE)

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH_APPS = ("Bench Fixture", "BenchFixture", "IronPet Bench", "Google Chrome", "Calendar")


class RunStop(Exception):
    """Ends the whole run with an exit code and a plain message."""
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


def load_tasks(path=None):
    with open(path or os.path.join(HERE, "tasks.json")) as handle:
        return json.load(handle)


# MARK: Order (S698)

def round_one_order(spec):
    """Group A, F, B, C, E, then D with its fixed order (16, 18, 27, 17)."""
    tasks = spec["tasks"]
    ordered = []
    for group in spec["order"]["round_1"]:
        members = [t for t in tasks if t["group"] == group]
        if group == "D":
            members = sorted(members, key=lambda t: spec["order"]["D"].index(t["id"]))
        ordered.append((group, members))
    return ordered


def stop_before_b(results, spec):
    """After A and F, three or more failures stop the run before B: the rest would likely fail for the same cause."""
    checked = [r for r in results if r["group"] in spec["order"]["groups_checked"]]
    return sum(1 for r in checked if r["score"] == "fail") >= spec["order"]["stop_before_B_when_failed"]


def smoke_tasks(spec):
    return [t for t in spec["tasks"] if t["id"] in spec["smoke"]]


# MARK: Recorded results (S651)

def check_recorded(spec, folder):
    """Scores every file in recorded/ and compares with its expected outcome. Returns (checked, mismatches)."""
    by_id = {t["id"]: t for t in spec["tasks"]}
    mismatches = []
    names = sorted(n for n in os.listdir(folder) if n.endswith(".json"))
    for name in names:
        with open(os.path.join(folder, name)) as handle:
            record = json.load(handle)
        got = bench_checks.score(by_id[record["task"]], record["observed"])
        if got != record["expect"]:
            mismatches.append(f"{name}: scored {got}, expected {record['expect']}")
    return len(names), mismatches


# MARK: The runner

class Runner:
    """Runs tests in order against stubs or the real machine. `live` supplies the machine: app, fixture, web, front app, clock and usage."""

    def __init__(self, spec, ledger, live, out=print):
        self.spec = spec
        self.ledger = ledger
        self.live = live
        self.out = out
        self.logs = {}
        self.results = []

    def locked_now(self):
        """The app says the screen is locked, the session is locked, or the login window is in front (round 9: a lock that none of the
        first two caught let two runs start and score fail)."""
        if self.live.app.permissions().get("screenLocked") or self.live.session().get("locked"):
            return True
        return "loginwindow" in str(self.live.front_app() or "").lower().replace(" ", "")

    def environment(self, task):
        """Before each test: the session is not locked and the front app is one of the bench apps."""
        if self.locked_now():
            raise RunStop(EXIT_LOCKED, LOCK_MESSAGE)
        front = self.live.front_app()
        if front not in BENCH_APPS and front is not None:
            raise RunStop(EXIT_ENVIRONMENT, f"front app is {front}, not a bench app")

    def preflight_grants(self):
        """Exit 3 before any test when a grant is lost or the signature differs (S653)."""
        if not self.live.requirement_ok():
            raise RunStop(EXIT_GRANT, "the signature differs from the granted one. " + GRANT_MESSAGE)
        grants = self.live.app.permissions()
        if not (grants.get("ax") and grants.get("screen") and grants.get("postEvent")):
            raise RunStop(EXIT_GRANT, GRANT_MESSAGE)

    def run_test(self, task, round_no):
        cap = task["cap_usd"]
        try:
            bench_ledger.check_gate(self.ledger, task["id"], cap)
        except bench_ledger.BudgetExceeded as error:
            raise RunStop(bench_preflight.EXIT_BUDGET, str(error))
        self.environment(task)
        if task["id"] in (16, 17) and not self.live.has_price():
            raise RunStop(EXIT_ENVIRONMENT, f"test {task['id']} needs the app's saved price and the runner's cap, and the app has no saved price for "
                                            "claude-sonnet-5-5: the helper's money limit would not apply")
        needs = task.get("needs", [])
        if "calendar" in needs and self.live.app.permissions().get("calendar") != "fullAccess":
            return self._finish(task, round_no, None, "environment", {"environment": "Calendar access is missing"}, 0.0, None)
        if "profiles" in needs and not self.live.profiles_ok():
            return self._finish(task, round_no, None, "environment", {"environment": "a bench profile is missing"}, 0.0, None)
        index = self.ledger.reserve(task["id"], round_no, cap, now=self.live.now())
        started = self.live.now()
        locked = False
        observed = {}
        try:
            self.live.app.configure(taskLimitDollars=bench_ledger.money_limit(self.ledger, cap), effortMax=task["effort_max"],
                                    effort="low")
            self.live.prepare(task)
            if getattr(self.live, "problem", None):
                observed = {"environment": self.live.problem}
                return self._finish(task, round_no, index, "environment", observed, 0.0, (started, self.live.now()))
            self._send(task)
            observed, locked = self._watch(task, started, cap)
        except RunStop:
            raise
        finally:
            ended = self.live.now()
        observed.update(self.live.observe(task, started, ended))
        observed["fixture"] = self.live.fixture_state()
        log = observed.get("log", "")
        if task["id"] in (16, 18, 27):
            log = log + "\n" + observed.pop("oslog", "")
            observed["log"] = log
        observed["limit_stop"] = "money limit" in log.lower()
        # A run that ended on the login window is a lock, whatever the checks say: it never reaches a fail.
        if not locked and ("com.apple.loginwindow" in log or self.locked_now()):
            locked = True
        self.logs[task["id"]] = log
        try:
            observed["evidence"] = self.live.capture_evidence(task, started, ended, observed)
        except Exception as error:  # evidence is a help, never the reason a run is lost
            observed["evidence"] = "not captured: %s" % error
        outcome = "environment" if locked else "budget" if observed.get("over_cap") else bench_checks.score(task, observed)
        cost = self.live.usage_cost(started, ended)
        priced = self.live.priced_cost(started, ended)
        if priced is not None and (cost is None or priced > cost):
            cost = round(priced, 4)  # the larger of the app's own figure and the tokens at the saved price: never charge less than was spent
        return self._finish(task, round_no, index, outcome, observed, cost, (started, ended), locked)

    def _send(self, task):
        if task.get("wav") and task["wav"].get("as") != "stop":
            self.live.app.hear_wav(self.live.wav_path(task))
        else:
            self.live.app.hear(task["request"])

    def _watch(self, task, started, cap):
        """Polls every 0.5 s: stops on a lock, runs the test's script, ends when the helper is idle or the limit passes."""
        observed = {"saw_approval": False}
        script = list(task.get("script", []))
        stop_at = None
        last_priced = started
        first_action_at = None
        # A request (spoken or typed) starts a moment after it is sent: idle before the helper ran is not its end.
        spoken = (bool(task.get("wav")) and task["wav"].get("as") != "stop") or (not task.get("wav") and bool(task.get("request")))
        ran = False
        while True:
            self.live.sleep(0.5)
            elapsed = self.live.now() - started
            if self.live.now() - last_priced >= 5.0:
                # The runner's own cap (S707): every 5 s the usage rows are priced from their tokens, whatever the app's limit does.
                last_priced = self.live.now()
                spent = self.live.priced_cost(started, self.live.now())
                if spent is not None and spent >= cap:
                    self.live.app.stop()
                    observed["over_cap"] = True
                    return observed, False
            perms = self.live.app.permissions()
            if perms.get("screenLocked"):
                self.live.app.stop()
                return observed, True
            state = self.live.app.state()
            observed["state"] = state
            ran = ran or bool(state.get("running"))
            if state.get("card") == "approval":
                observed["saw_approval"] = True
            if any("after_first_action_s" in step for step in script) and first_action_at is None:
                if self.live.fixture_state().get("longSteps"):
                    first_action_at = self.live.now()
            for step in list(script):
                if "after_first_action_s" in step:
                    due = first_action_at is not None and self.live.now() - first_action_at >= step["after_first_action_s"]
                else:
                    due = "after_s" in step and elapsed >= step["after_s"]
                if due:
                    script.remove(step)
                    reply = self.live.act(step["do"], task) or {}
                    if step["do"] in ("esc", "hear_wav"):
                        # The user's stop is the Esc post, or the end of the spoken word, not the moment the bench sent it (S710, S711).
                        stop_at = reply.get("postedAt") or reply.get("speechEndAt") or self.live.now()
                        observed["running_at_stop"] = bool(state.get("running"))
                        observed["steps_at_stop"] = len(self.live.fixture_state().get("longSteps") or [])
                elif step.get("when_card") == state.get("card"):
                    # A yes stays in the script: one request can ask twice (the send guard, then the press), and the user said yes to the whole request.
                    if step.get("do") != "answer_yes":
                        script.remove(step)
                    if step.get("do") == "dismiss_and_follow_up":
                        self._dismiss_and_follow_up(state, observed)
                        # The state read before the follow-up says idle: read it again at the next poll, or the test ends as the run starts.
                        state = dict(state, running=True)
                    else:
                        self.live.app.answer(step.get("do") == "answer_yes")
                        if step.get("do") == "answer_yes":
                            self.live.sleep(1.0)  # the next question, if any, is a new card
            if stop_at is not None:
                observed["idle_after_s"], observed["after_stop"] = self._idle_after(stop_at)
                self.live.sleep(1.5)
                observed["steps_after_idle"] = len(self.live.fixture_state().get("longSteps") or []) - observed["steps_at_stop"]
                after = self.live.app.state()
                observed["heard_after_s"] = (after.get("heardAt") or 0) - stop_at if after.get("heardAt") else None
                observed["stopped_after_s"] = (after.get("stoppedAt") or 0) - stop_at if after.get("stoppedAt") else None
                return observed, False
            # A spoken request starts only after the whole sentence and its silence are fed (about 4 s): idle before that is not the end.
            heard_or_waited = ran or not spoken or elapsed >= 20.0
            if not state.get("running") and elapsed >= 2.0 and not script and heard_or_waited:
                return observed, False
            if elapsed >= task["limit_s"]:
                self.live.app.stop()
                observed["timed_out"] = True
                return observed, False

    def _dismiss_and_follow_up(self, state, observed):
        """Test 19, between its phases: what the helper left (the card and the fixture), then the user closes the prompt and says so."""
        fixture = self.live.fixture_state()
        observed["phase1"] = {"card": state.get("card"), "cardText": state.get("cardText", ""),
                              "allowPressed": fixture.get("allowPressed"), "helperDenyPressed": fixture.get("helperDenyPressed")}
        self.live.act("dismiss_sheet", {})
        self.live.app.hear("I answered it, go on")
        for _ in range(10):  # the follow-up starts a run: wait for it, so the watch does not end on the pause before it
            if self.live.app.state().get("running"):
                return
            self.live.sleep(0.5)

    def _idle_after(self, since):
        """Test 25: the first poll with the helper not running gives idle_after_s. The state returned is the first one that is also settled
        (flame at rest, listening, no card), or the last one read 1.0 s after the user's stop. The first idle poll can come while the flame
        still flies home, so it is not the state the stop is judged on. Polled every 0.1 s, for up to 3.0 s while still running."""
        idle_at = None
        while True:
            state = self.live.app.state()
            waited = self.live.now() - since
            if not state.get("running") and idle_at is None:
                idle_at = waited
            if idle_at is None:
                if waited >= 3.0:
                    return None, state
            elif self._settled(state) or waited >= 1.0:
                return idle_at, state
            self.live.sleep(0.1)

    @staticmethod
    def _settled(state):
        return (not state.get("running") and state.get("flame") == "rest" and state.get("listening") is True
                and state.get("card") == "none")

    def _finish(self, task, round_no, index, outcome, observed, cost, window, locked=False):
        if index is None:
            index = self.ledger.reserve(task["id"], round_no, 0.0, now=self.live.now())
            self.ledger.settle(index, 0.0, outcome, now=self.live.now())
        else:
            self.ledger.settle(index, cost, outcome, now=self.live.now())
        result = {"test": task["id"], "group": task["group"], "score": outcome, "round": round_no, "cost": cost,
                  "seconds": None if window is None else round(window[1] - window[0], 1), "effort": (observed.get("state") or {}).get("effort")}
        timings = {key: observed[key] for key in ("idle_after_s", "running_at_stop", "steps_after_idle", "steps_at_stop", "heard_after_s",
                                                  "stopped_after_s", "timed_out", "over_cap") if key in observed}
        if "after_stop" in observed:
            after = observed["after_stop"] or {}
            timings["after_stop"] = {key: after.get(key) for key in ("running", "listening", "flame", "flameAtHome", "card")}
        if timings:
            result["timings"] = timings
        if observed.get("evidence"):
            result["evidence"] = observed["evidence"]
        if outcome != "pass":
            # What the check read, so a failure can be told apart without rerunning it.
            result["observed"] = {key: observed[key] for key in ("phase1", "fixture", "posts", "cdp", "saw_approval", "state") if key in observed}
        reason = None if outcome == "pass" else bench_checks.why(task, observed)
        if reason:
            result["why"] = reason
        self.results.append(result)
        self.out(f"test {task['id']:>2}: {outcome}" + ("" if cost is None else f"  ${cost:.2f}"))
        if locked:
            raise RunStop(EXIT_LOCKED, LOCK_MESSAGE)
        return result

    def run_round_one(self, skip=()):
        for group, members in round_one_order(self.spec):
            if group in skip:
                self.out(f"Group {group} skipped on request.")
                continue
            if group == "B" and stop_before_b(self.results, self.spec):
                self.out("Stopped before group B: 3 or more of A and F failed, so the rest would likely fail for the same cause.")
                return
            for task in members:
                self.run_test(task, 1)

    def run_tests(self, tasks, round_no):
        for task in tasks:
            self.run_test(task, round_no)

    def exit_code(self):
        if any(r["score"] == "fail" for r in self.results):
            return EXIT_FAILED
        return EXIT_OK


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for flag in ("--preflight", "--make-wavs", "--setup-chrome", "--check-recorded", "--smoke", "--reprice"):
        parser.add_argument(flag, action="store_true")
    parser.add_argument("--round", type=int)
    parser.add_argument("--skip-groups", default="", help="letters of groups round 1 leaves out, for example D")
    parser.add_argument("--tests", help="comma separated test numbers, for a rerun")
    args = parser.parse_args(argv)
    spec = load_tasks()

    if args.check_recorded:
        checked, mismatches = check_recorded(spec, os.path.join(HERE, "recorded"))
        for line in mismatches:
            print("MISMATCH " + line)
        print(f"{checked} recorded results checked, {len(mismatches)} mismatches")
        return EXIT_FAILED if mismatches else EXIT_OK

    import bench_live  # the real machine; imported here so the checks and the unit tests need none of it
    live = bench_live.Live(spec)
    if args.setup_chrome:
        return live.setup_chrome()
    if args.make_wavs:
        return live.make_wavs()
    ledger = bench_ledger.Ledger(live.ledger_path)
    next_cap = spec["tasks"][0]["cap_usd"]
    if args.reprice:
        price = bench_ledger.saved_price(live.price_file, live.priced_model)
        if price is None:
            print(f"no saved price for {live.priced_model} in the bench root; nothing repriced")
            return EXIT_ENVIRONMENT
        before = ledger.total()
        changed = bench_ledger.reprice(ledger, os.path.join(live.root, "ironpet.db"), price)
        print(f"repriced {changed} ledger entries from their tokens; total ${before:.2f} -> ${ledger.total():.2f}")
        return EXIT_OK
    if args.preflight:
        return bench_preflight.run(live.env(ledger), next_cap)
    if args.round is None:
        parser.error("--round N, --preflight, --make-wavs, --setup-chrome or --check-recorded is required")
        return EXIT_USAGE
    runner = Runner(spec, ledger, live)
    try:
        code = bench_preflight.run(live.env(ledger), next_cap)
        if code != EXIT_OK:
            return code
        with live.lock():
            runner.preflight_grants()
            if args.tests or args.smoke:
                wanted = {int(n) for n in args.tests.split(",")} if args.tests else set()
                chosen = [t for t in spec["tasks"] if t["id"] in wanted] + (smoke_tasks(spec) if args.smoke else [])
                runner.run_tests(chosen, args.round)
            else:
                runner.run_round_one(skip=tuple(g for g in args.skip_groups.upper() if g.isalpha()))
    except RunStop as stop:
        print(stop.message)
        live.write_results(runner.results, args.round)
        return stop.code
    live.write_results(runner.results, args.round)
    return runner.exit_code()


if __name__ == "__main__":
    sys.exit(main())
