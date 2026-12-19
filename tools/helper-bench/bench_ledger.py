"""The benchmark's money: a ledger of numbers and ids, and the gate in front of every test.

His budget is $20 for every run, round and rerun of the benchmark. The ledger counts only the Claude API calls the bench copy makes.
The gate stops at $19.00 (a $1 margin for the difference between the app's cost estimate and the real bill). The file holds numbers and
ids only: test, round, start, end, cap, cost and outcome. It never holds a key, a request text or a page address (S697).
"""
import json
import os
import sqlite3
import tempfile
import time

TOTAL_BUDGET = 20.00
GATE_LIMIT = 19.00
OUTCOMES = ("pass", "fail", "budget", "environment")


class BudgetExceeded(Exception):
    """The next test could pass the budget. The runner exits with code 5 and this message."""


class Ledger:
    def __init__(self, path):
        self.path = path
        self.entries = []
        if os.path.exists(path):
            try:
                with open(path) as handle:
                    self.entries = json.load(handle).get("entries", [])
            except (OSError, ValueError):
                # An unreadable ledger must not read as an empty one: that would hide spending. Keep the file and stop.
                raise BudgetExceeded(f"Benchmark budget: the ledger {path} cannot be read; nothing more will be spent until it is fixed.")

    def total(self):
        """Every finished test at its cost; every reservation without an end at its full cap."""
        return round(sum(e["cost"] if e.get("cost") is not None else e["cap"] for e in self.entries), 4)

    def reserve(self, test, round_no, cap, now=None):
        self.entries.append({"test": test, "round": round_no, "start": now if now is not None else time.time(), "end": None,
                             "cap": cap, "cost": None, "outcome": None})
        self._save()
        return len(self.entries) - 1

    def settle(self, index, cost, outcome, now=None):
        """Replaces the reservation with what the test really cost. A cost of None leaves the full cap charged."""
        assert outcome in OUTCOMES, outcome
        entry = self.entries[index]
        entry.update({"end": now if now is not None else time.time(), "cost": None if cost is None else round(cost, 4), "outcome": outcome})
        self._save()

    def _save(self):
        folder = os.path.dirname(self.path) or "."
        os.makedirs(folder, exist_ok=True)
        handle, temporary = tempfile.mkstemp(dir=folder, prefix=".ledger-", suffix=".part")
        with os.fdopen(handle, "w") as out:
            json.dump({"entries": self.entries}, out, indent=1, sort_keys=True)
        os.replace(temporary, self.path)


def check_gate(ledger, test, cap):
    """Raises BudgetExceeded when the spent total plus this test's cap would pass $19.00 (S692)."""
    spent = ledger.total()
    if spent + cap > GATE_LIMIT + 1e-9:
        raise BudgetExceeded(f"Benchmark budget: ${spent:.2f} of ${TOTAL_BUDGET:.2f} spent; test {test} has a cap of ${cap:.2f}, "
                             "which could pass the budget. Stopped; nothing more will be spent.")


def money_limit(ledger, cap):
    """The helper's money limit for one test: its cap, or what is left under the gate when that is less (S693)."""
    return round(max(0.0, min(cap, GATE_LIMIT - ledger.total())), 2)


def usage_cost(database, start, end):
    """The cost of the bench copy's API calls between two times, from its usage rows. None when the rows cannot be read, so the full
    cap stays charged (S695). A readable database with no rows in the window is a test that spent nothing."""
    try:
        connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True, timeout=2)
        try:
            row = connection.execute("SELECT SUM(cost), COUNT(*) FROM usage_events WHERE at >= ? AND at <= ?", (start, end)).fetchone()
        finally:
            connection.close()
    except sqlite3.Error:
        return None
    return float(row[0] or 0.0)
