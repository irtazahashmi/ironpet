#!/usr/bin/env python3
"""Tests for the parts of main_thread_bench.py that read the probe file and `sample`. Run: python3 -m unittest scripts/test_main_thread_bench.py"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import main_thread_bench as mb  # noqa: E402

SAMPLE = """Analysis of sampling IronPet (pid 1) every 1 millisecond
Call graph:
    8000 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
    + 8000 start  (in dyld) + 1  [0x1]
    +   7000 NSApplicationMain  (in AppKit) + 1  [0x2]
    +     900 ChatViewModel.refresh(message:)  (in IronPet) + 8  [0x3]
    +     ! 700 MarkdownParser.parse(_:)  (in IronPet) + 8  [0x4]
    +     200 JSONDecoder.decode<A>(_:from:)  (in IronPet) + 8  [0x5]
    +     50 __CFRunLoopDoSource0  (in CoreFoundation) + 1  [0x6]
    8000 Thread_2: Dispatch queue: other
    + 8000 SQLite.step  (in IronPet) + 1  [0x7]

Total number in stack (recursive counted multiple, when >=5):
"""


class ProbeFile(unittest.TestCase):
    def lines(self, *passes):
        f = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        for p in passes:
            f.write(json.dumps(p) + "\n")
        f.write("not json\n")
        f.close()
        self.addCleanup(os.unlink, f.name)
        return f.name

    def test_passes_outside_the_window_are_dropped(self):
        path = self.lines({"start": 5, "milliseconds": 30, "database": []}, {"start": 50, "milliseconds": 30, "database": []})
        self.assertEqual([p["start"] for p in mb.read_passes(path, 10, 100)], [50])

    def test_a_missing_file_has_no_passes(self):
        self.assertEqual(mb.read_passes("/nonexistent/probe.jsonl", 0, 1), [])

    def test_summary_counts_passes_over_the_threshold_per_minute_and_sums_database_calls_by_function(self):
        calls = lambda ms: [{"kind": "read", "milliseconds": ms, "function": "Store.load"}]
        passes = [{"start": 1, "milliseconds": 20, "database": calls(18)}, {"start": 2, "milliseconds": 40, "database": calls(30)},
                  {"start": 3, "milliseconds": 15, "database": calls(14)}]
        s = mb.summarize(passes, 30)
        self.assertEqual(s["passes"], 2)
        self.assertAlmostEqual(s["passes_per_minute"], 4.0)
        self.assertEqual(s["longest"], 40)
        self.assertAlmostEqual(s["blocked_per_minute"], 120.0)
        self.assertEqual(s["db"], [("read Store.load", 48.0)])


class Sample(unittest.TestCase):
    def test_only_the_main_thread_counts_and_run_loop_frames_are_skipped(self):
        frames = mb.main_thread_frames(SAMPLE)
        self.assertEqual(frames, {"ChatViewModel.refresh(message:)": 900, "MarkdownParser.parse(_:)": 700,
                                  "JSONDecoder.decode<A>(_:from:)": 200})
        self.assertEqual(mb.top_frames(frames, 2)[0], ("ChatViewModel.refresh(message:)", 900))

    def test_causes_mix_database_and_sample_rows_by_size(self):
        s = mb.summarize([{"start": 1, "milliseconds": 50, "database": [{"kind": "write", "milliseconds": 45, "function": "A.save"}]}], 60)
        rows = mb.causes(s, [("Parser", 900)], 3)
        self.assertEqual([r[0] for r in rows], ["sample Parser", "db write A.save"])
        self.assertIn("| idle |", mb.table_row("idle", s, [("Parser", 900)]))


if __name__ == "__main__":
    unittest.main()
