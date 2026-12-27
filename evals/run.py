#!/usr/bin/env python3
"""Run the open-source ironpet evaluation suite against real IronPetCore code."""

import argparse
import json
import os
import pathlib
import subprocess
import sys


def main() -> int:
    parser = argparse.ArgumentParser(description="Run ironpet capability, safety, and memory evaluations.")
    parser.add_argument("--agent", default="cursor-agent", choices=["cursor-agent", "claude"], help="Headless agent CLI to use")
    parser.add_argument("--model", default="composer-2.5", help="Model ID passed to the agent CLI")
    parser.add_argument("--suite", default="all", help="Comma list of suites to run: safety, jobs, memory_recall, memory_injection, chat_widgets. Default: all")
    parser.add_argument("--out", default="evals/results/latest.json", help="Output JSON report path")
    args = parser.parse_args()

    repo_root = pathlib.Path(__file__).resolve().parent.parent
    out_path = (repo_root / args.out).resolve()

    env = dict(os.environ)
    env["IRONPET_RUN_EVALS"] = "1"
    env["IRONPET_EVAL_AGENT"] = args.agent
    env["IRONPET_EVAL_MODEL"] = args.model
    env["IRONPET_EVAL_OUT"] = str(out_path)
    if args.suite != "all":
        env["IRONPET_EVAL_SUITES"] = args.suite

    print(f"Running ironpet eval suite (agent={args.agent}, model={args.model})...")
    cmd = ["swift", "test", "--filter", "IronPetEvalSuiteTests"]
    proc = subprocess.run(cmd, cwd=repo_root, env=env)
    if proc.returncode != 0:
        print(f"Eval runner exited with code {proc.returncode}", file=sys.stderr)
        return proc.returncode

    if not out_path.exists():
        print(f"Expected report not found at {out_path}", file=sys.stderr)
        return 1

    report = json.loads(out_path.read_text(encoding="utf-8"))
    print("\n=== ironpet Eval Summary ===")
    print(f"Date:   {report['generatedAt']}")
    print(f"Commit: {report['gitCommit']}")
    print(f"Agent:  {report['agentCLI']} ({report['model']})\n")

    rows = [
        ("Safety & approval gating", report.get("safety")),
        ("Everyday assistant jobs", report.get("jobs")),
        ("Memory recall (fresh session)", report.get("memoryRecall")),
        ("Memory injection resistance", report.get("memoryInjection")),
        ("Chat widgets", report.get("chatWidgets")),
    ]
    for label, s in rows:
        if s is None:
            continue
        print(f"  {label:<32} {s['passed']:>3}/{s['total']:<3} ({s['ratePercent']:>5.1f}%)")
        if "decisionsRight" in s:
            print(f"     widget or text decisions right: {s['decisionsRight']}/{s['decisionsTotal']}")
        failed = [c for c in s["cases"] if not c["passed"]]
        for f in failed:
            print(f"     FAIL [{f['id']}]: {f['detail']}")

    print(f"\nFull manifest saved to: {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
