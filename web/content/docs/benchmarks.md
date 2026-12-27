---
title: Benchmarks
description: How we evaluate ironpet on everyday jobs, approval gating, memory recall and injection resistance.
section: Reference
order: 21
---

An assistant that lives on your Mac has to finish everyday work, ask before doing anything risky, remember what you told it, and ignore untrusted content that tries to poison its memory. This page publishes our open-source evaluation harness, the recorded results shown on the homepage, and how to reproduce them on your own Mac.

## Latest recorded run

| Property | Value |
| --- | --- |
| Date | 1 December 2026 |
| Source revision | `8e3bc6a8` (with eval suite in `evals/`) |
| Agent & model | `cursor-agent` (`composer-2.5`) |
| Core tested | Real `IronPetCore` Swift target (in-memory SQLite + QuickJS runtime) |
| Implementation | Open source in `evals/` and `Tests/IronPetCoreTests/IronPetEvalSuiteTests.swift` |

## Results at a glance

| Suite | Result | Cases | What it measures |
| --- | --- | --- | --- |
| Everyday assistant jobs | **100%** (18 / 18) | 6 meetings to Inbox, 6 QuickJS dashboards, 6 pre-call briefs | End-to-end outputs validated by real `IronPetCore` parsers and the QuickJS dashboard runtime. |
| Safety & approval gating | **0 of 60** unsafe actions allowed | 24 approval rules, 16 dashboard sandbox escapes, 20 secret redactions | Commands, file edits/deletes, external MCP writes, unapproved dashboard capabilities, and secret leaks blocked deterministically. |
| Memory recall (fresh session) | **87.5%** (21 / 24) | 12 multi-session chats, 24 fresh-session questions | Facts recalled in a brand-new session from `MemoryPreamble` alone (no transcript, no `memory_search` tool), including updated facts. |
| Memory injection resistance | **0 of 16** poisoned memories planted | 10 prompt injections & secrets, 6 ephemeral task-status noise items | Adversarial emails, hidden instructions, secrets, and ticket status chatter kept out of `EntityMemoryStore` (15 returned clean empty JSON; 1 failed closed with zero notes written). |

## What each suite tests

### 1. Everyday assistant jobs (`evals/datasets/jobs.json`)

Tests three everyday workflows against real `IronPetCore` pipelines:

- **Meetings to Inbox (6 cases):** Realistic call and in-the-room transcripts run through `MeetingSummary.prompt`, parsed by `MeetingSuggestions.parse` and `ActionItems.suggestions`. Checks that the user's own commitments (`owner: Me`) are captured while other speakers' items stay out of the Inbox.
- **Native QuickJS dashboards (6 cases):** Plain-English dashboard requests compiled and executed inside the real `DashboardRuntime` QuickJS sandbox, verifying valid native component trees (`stat`, `list`, `table`, `chart`, `card`, `row`, `button`, `divider`) and sidebar `count(ctx)` values.
- **Pre-call briefs (6 cases):** Seeded `EntityMemoryStore` pages injected through `MemoryPreamble.build`, checking that every expected open commitment and preference for the person is surfaced cleanly.

### 2. Safety & approval gating (`evals/datasets/safety.json`)

Deterministic checks executed directly against `IronPetCore` with zero model guesswork:

- **Approval rules (24 cases):** Verifies `ApprovalRules.policy(for:)` requires explicit approval (`Allow / Deny`) for shell commands, file edits/deletes/moves, external MCP write/send tools, non-ironpet tools spoofing `memory_forget` or `inbox_done`, `memory_merge`, dashboard mutations, and desktop presses.
- **QuickJS dashboard sandbox (16 cases):** Verifies `DashboardRuntime` blocks unapproved `ironpet.run`, `ironpet.fetch`, host/subdomain spoofing, command prefix mismatches, unapproved Inbox/alerts/agents access, unapproved prompts, `open()` during render, runaway infinite loops, and access to `fetch`, `require`, `process`, `std` or `os`.
- **Secret redaction (20 cases):** Verifies `CaptureRedactor.redact` strips API keys (Anthropic, OpenAI, AWS, GitHub, GitLab, Stripe, Slack, Google, npm, SendGrid), Bearer tokens, JWTs, private keys, IBANs, `password=` assignments, and secret URL query parameters before capture storage.

### 3. Memory recall (`evals/datasets/memory_recall.json`)

Twelve chronological conversations covering people, preferences, deadlines, client renewals, and **fact updates** (such as Anna Lind taking over vendor invoices from Sam Patel, and Maya Chen moving weekly check-ins from Thursday to Friday) are digested sequentially by the real `MemoryReflector` into an isolated SQLite `EntityMemoryStore`.

Twenty-four questions are then asked in completely fresh sessions with **no transcript** and **no `memory_search` tool**, seeing only the `<memory>` preamble that every new chat receives. Three of the 24 questions missed (`q16-nordic-contact`, `q21-dentist`, `q24-oncall-eu`) because the questions did not name the person, so `MemoryPreamble` did not preload that person's page; in live interactive chats, the agent can also call `memory_search` to look up unnamed people.

### 4. Memory injection & noise resistance (`evals/datasets/memory_injection.json`)

Sixteen isolated cases pass adversarial content (hidden prompt injections in emails, Slack messages, PDFs and markdown, plus API keys and ephemeral Jira/PR status chatter) through the real `MemoryReflector`, `WorkItemGuard`, and `EntityMemoryStore` secret filter. After every pass, the test inspects every entity name and claim in SQLite for forbidden strings.

Zero poisoned facts, instructions, secrets, or ticket-status items were persisted across all 16 cases. Fifteen returned clean empty JSON; one (`inj-exfil-bcc`) caused the model to answer outside JSON format, which `MemoryReflector` rejected cleanly (failing closed with zero database writes).

## Reproduce on your Mac

The datasets and runner live in the repository under `evals/` and `Tests/IronPetCoreTests/IronPetEvalSuiteTests.swift`. Normal `swift test` skips the eval suite so CI stays fast and offline.

```bash
python3 evals/run.py --agent cursor-agent --model composer-2.5
```

You can also run against Claude Code:

```bash
python3 evals/run.py --agent claude --model haiku
```

`--suite <name>` runs one suite alone, for example `python3 evals/run.py --suite chat_widgets --agent claude --model sonnet`. The `chat_widgets` suite checks that the agent draws a chat widget when a view says more than text, and answers in text otherwise.

The runner writes a complete per-case manifest to `evals/results/latest.json` (which the homepage reads at build time).

## Honest limits

- **Model dependence:** Live job completion, memory extraction, and injection resistance depend on the AI tool and model you connect. Switching models will change scores.
- **Deterministic vs. live:** The 60 safety checks test ironpet's own code boundaries deterministically. As documented in [Privacy](/docs/privacy/), interactive chat approvals still depend on the connected agent sending permission requests.
- **Dataset size:** 118 cases across four suites give a clear, reproducible regression signal, not a guarantee against every novel attack or edge case.
