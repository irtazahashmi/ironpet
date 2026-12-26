#!/usr/bin/env python3
"""Tests for the parts of power_bench.py that read `top`. Run: python3 -m unittest scripts/test_power_bench.py"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import power_bench as pb  # noqa: E402

HEADER = """Processes: 754 total, 3 running, 751 sleeping, 4257 threads
{time}
Load Avg: 2.62, 1.27, 0.96
CPU usage: 10.48% user, 7.69% sys, 81.81% idle
Disks: 195842588/5160G read, 144564732/9984G written.

PID    %CPU IDLEW POWER
"""


def top_output(pid, rows, start="2026/12/26 16:44:44"):
    """rows: [(cpu, idlew, power)] as top prints them, one per second from `start`."""
    h, m, s = (int(x) for x in start.split(" ")[1].split(":"))
    base = h * 3600 + m * 60 + s
    out = []
    for i, (cpu, idlew, power) in enumerate(rows):
        t = (base + i) % 86400
        stamp = f"2026/12/26 {t // 3600:02d}:{t % 3600 // 60:02d}:{t % 60:02d}"
        out.append(HEADER.format(time=stamp) + f"{pid}  {cpu}  {idlew}  {power}  \n")
    return "".join(out).splitlines()


class ParseTop(unittest.TestCase):
    def test_idlew_is_a_running_total_so_the_rate_is_its_rise(self):
        # Real top output for a process that sleeps 10 ms in a loop: the total climbs by about 65 a second.
        lines = top_output(2345, [(0.0, "75", 0.0), (0.0, "135+", 2.6), (0.0, "200+", 3.2), (0.0, "274+", 3.6), (0.0, "329+", 2.7)])
        s = pb.summarize_top(pb.parse_top(lines, 2345))
        self.assertAlmostEqual(s["wakeups"], (329 - 75) / 4)
        self.assertEqual(s["peak_wakeups"], 74)
        # The first sample is the average since launch, so power averages the other four.
        self.assertAlmostEqual(s["power"], (2.6 + 3.2 + 3.6 + 2.7) / 4)

    def test_a_quiet_process_has_no_wakeups_whatever_the_total_is(self):
        lines = top_output(2342, [(0.0, "9", 0.0)] * 5)
        s = pb.summarize_top(pb.parse_top(lines, 2342))
        self.assertEqual(s["wakeups"], 0)
        self.assertEqual(s["peak_wakeups"], 0)

    def test_the_first_sample_does_not_count_for_cpu(self):
        lines = top_output(7, [(90.0, "1", 5.0), (1.0, "1", 1.0), (3.0, "1", 1.0)])
        s = pb.summarize_top(pb.parse_top(lines, 7))
        self.assertAlmostEqual(s["avg_cpu"], 2.0)
        self.assertEqual(s["peak_cpu"], 3.0)
        self.assertEqual(s["samples"], 2)

    def test_a_slow_sample_counts_its_real_seconds(self):
        lines = top_output(7, [(1.0, "0", 1.0), (1.0, "10", 1.0)], start="2026/12/26 10:00:00")
        lines += top_output(7, [(1.0, "30", 1.0)], start="2026/12/26 10:00:04")
        s = pb.summarize_top(pb.parse_top(lines, 7))
        self.assertAlmostEqual(s["wakeups"], 30 / 4)
        self.assertAlmostEqual(s["peak_wakeups"], 10)  # the slow sample spreads its 20 over 3 seconds

    def test_abbreviated_and_signed_values(self):
        self.assertEqual(pb.top_number("12K"), 12000)
        self.assertEqual(pb.top_number("1.5M+"), 1500000)
        self.assertEqual(pb.top_number("7-"), 7)

    def test_the_clock_wraps_at_midnight(self):
        lines = top_output(7, [(1.0, "0", 1.0), (1.0, "10", 1.0), (1.0, "20", 1.0)], start="2026/12/26 23:59:58")
        samples = pb.parse_top(lines, 7)
        self.assertEqual([t for t, *_ in samples], [86398, 86399, 86400])
        self.assertAlmostEqual(pb.summarize_top(samples)["wakeups"], 10)

    def test_other_pids_and_too_few_samples_are_ignored(self):
        lines = top_output(8, [(1.0, "5", 1.0), (1.0, "6", 1.0)])
        self.assertEqual(pb.parse_top(lines, 7), [])
        self.assertIsNone(pb.summarize_top(pb.parse_top(top_output(7, [(1.0, "5", 1.0)] * 2), 7)))


class Rows(unittest.TestCase):
    def result(self, **extra):
        r = {"profile": "idle-default", "build": "main", "avg_cpu": 1.0, "peak_cpu": 2.0, "wakeups": 3.0, "peak_wakeups": 9,
             "power": 1.5, "cpu_seconds": 6.0, "assertions": [], "notes": [], "load": "2 to 3, peak 3.0", "noisy": False}
        r.update(extra)
        return r

    def test_row_matches_the_header_columns(self):
        self.assertEqual(pb.row(self.result()).count("|"), pb.HEADER.splitlines()[0].count("|"))

    def test_noisy_is_marked_and_a_gap_is_not_measured(self):
        text = pb.row(self.result(notes=["wake word unavailable", "noisy: load rose to 9.0, above 4"], noisy=True))
        self.assertIn("not measured: wake word unavailable", text)
        self.assertIn("noisy: load rose to 9.0", text)
        self.assertNotIn("not measured: noisy", text)

    def test_every_profile_file_loads(self):
        for name in pb.profile_names():
            self.assertIn("config", pb.load_profile(name))


if __name__ == "__main__":
    unittest.main()
