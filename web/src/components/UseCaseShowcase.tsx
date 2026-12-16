"use client";

import Link from "next/link";
import { useEffect, useRef, useState, type ReactNode } from "react";
import { cellPosition, rows } from "@/components/ghost/atlas";

type UseCaseId = "prep" | "meetings" | "screen" | "watchers" | "dashboards" | "agents" | "breaks";

type UseCase = {
  id: UseCaseId;
  num: string;
  title: string;
  summary: string;
  href: string;
  docLabel: string;
  tone: "warm" | "blush" | "ice";
  animated?: boolean;
};

const useCases: UseCase[] = [
  {
    id: "prep",
    num: "01",
    title: "Prep before every call",
    summary: "Opens plain, local Memory pages for the person and project you're about to meet.",
    href: "/docs/memory/",
    docLabel: "How Memory works",
    tone: "warm",
    animated: true,
  },
  {
    id: "meetings",
    num: "02",
    title: "Capture meetings into Inbox",
    summary: "Summarizes Zoom, Teams, Slack or room calls and turns your promises into Inbox items.",
    href: "/docs/meetings/",
    docLabel: "Meetings & Inbox",
    tone: "blush",
    animated: true,
  },
  {
    id: "screen",
    num: "03",
    title: "Ask about anything on screen",
    summary: "Press ⇧⌥⌘G to point at a spreadsheet, email or chart and get answers with no copy-paste.",
    href: "/docs/screen/",
    docLabel: "Screen help",
    tone: "ice",
    animated: true,
  },
  {
    id: "watchers",
    num: "04",
    title: "Run quiet background watchers",
    summary: "Checks URLs, GitHub, email or local commands on a schedule and pops a bubble on change.",
    href: "/docs/automations/",
    docLabel: "Automations",
    tone: "ice",
    animated: true,
  },
  {
    id: "dashboards",
    num: "05",
    title: "Build a mini dashboard in plain English",
    summary: "Ask for a custom sidebar board and ironpet builds a native view with saved local state.",
    href: "/docs/dashboards/",
    docLabel: "Dashboards",
    tone: "warm",
  },
  {
    id: "agents",
    num: "06",
    title: "Supervise coding agents",
    summary: "Watches Claude Code, Cursor and Codex with inline Allow / Deny cards and parallel pets.",
    href: "/docs/agents/",
    docLabel: "Coding agents guide",
    tone: "ice",
  },
  {
    id: "breaks",
    num: "07",
    title: "Take breaks that respect your focus",
    summary: "Active-keyboard water and stretch reminders where Ghost drinks along with you.",
    href: "/docs/automations/",
    docLabel: "Break reminders",
    tone: "warm",
  },
];

function AnimatedStage({
  tone,
  screenClass,
  replayKey,
  children,
}: {
  tone: "warm" | "blush" | "ice";
  screenClass: string;
  replayKey: number;
  children: ReactNode;
}) {
  const screenRef = useRef<HTMLDivElement>(null);
  const timersRef = useRef<ReturnType<typeof setTimeout>[]>([]);

  useEffect(() => {
    const el = screenRef.current;
    if (!el) return;

    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    const nodes = Array.from(el.querySelectorAll<HTMLElement>("[data-at]")).map((node) => ({
      node,
      at: Number(node.dataset.at),
      until: node.dataset.until ? Number(node.dataset.until) : Number.POSITIVE_INFINITY,
    }));
    const ticks = [...new Set(nodes.flatMap((n) => [n.at, n.until]).filter(Number.isFinite))].sort((a, b) => a - b);

    const applyAt = (ms: number) => {
      for (const item of nodes) {
        item.node.classList.toggle("is-in", item.at <= ms);
        item.node.classList.toggle("is-out", item.until <= ms);
      }
    };

    const clearTimers = () => {
      for (const id of timersRef.current) clearTimeout(id);
      timersRef.current = [];
    };

    if (reduced) {
      el.dataset.story = "done";
      const end = ticks.length ? ticks[ticks.length - 1] + 1 : 9999;
      applyAt(end);
      return;
    }

    el.dataset.story = "ready";
    applyAt(-1);

    let raf2 = 0;
    const raf1 = requestAnimationFrame(() => {
      raf2 = requestAnimationFrame(() => {
        el.dataset.story = "play";
        timersRef.current = ticks.map((ms) => setTimeout(() => applyAt(ms), ms));
      });
    });

    return () => {
      cancelAnimationFrame(raf1);
      cancelAnimationFrame(raf2);
      clearTimers();
    };
  }, [replayKey]);

  return (
    <div className={`story-stage showcase-stage is-${tone}`}>
      <div className="story-panel">
        <div ref={screenRef} className={`pet-screen ${screenClass}`}>
          {children}
        </div>
      </div>
    </div>
  );
}

function DashboardPreview() {
  const [filter, setFilter] = useState<"all" | "open" | "done">("all");
  const [items, setItems] = useState([
    { id: "1", text: "Send Maya the revised Q3 timeline", tag: "Due Fri", done: false },
    { id: "2", text: "Review PR #412 · auth token refresh", tag: "GitHub", done: false },
    { id: "3", text: "Share load test summary with ops", tag: "Inbox", done: true },
  ]);

  function toggleItem(id: string) {
    setItems((prev) => prev.map((item) => (item.id === id ? { ...item, done: !item.done } : item)));
  }

  const visible = items.filter((item) => (filter === "all" ? true : filter === "done" ? item.done : !item.done));
  const openCount = items.filter((i) => !i.done).length;

  return (
    <div className="story-stage showcase-stage is-warm">
      <div className="story-panel">
        <div className="pet-screen">
          <div className="sc-board-prompt">
            <span>Prompt:</span> “Build a sidebar board of what needs me today”
          </div>
          <div className="sc-board">
            <div className="sc-board-head">
              <div>
                <strong>Needs me today</strong>
                <span>{openCount} open · Saved locally</span>
              </div>
              <div className="sc-board-tabs" role="tablist" aria-label="Filter board items">
                {(["all", "open", "done"] as const).map((tab) => (
                  <button
                    key={tab}
                    type="button"
                    role="tab"
                    aria-selected={filter === tab}
                    className={filter === tab ? "is-active" : undefined}
                    onClick={() => setFilter(tab)}
                  >
                    {tab === "all" ? "All" : tab === "open" ? "Open" : "Done"}
                  </button>
                ))}
              </div>
            </div>
            <ul className="sc-board-list">
              {visible.map((item) => (
                <li key={item.id}>
                  <label className={`sc-board-row${item.done ? " is-done" : ""}`}>
                    <input type="checkbox" checked={item.done} onChange={() => toggleItem(item.id)} />
                    <span className="sc-board-text">{item.text}</span>
                    <span className="sc-board-tag">{item.tag}</span>
                  </label>
                </li>
              ))}
              {visible.length === 0 && <li className="sc-board-empty">Nothing left in this filter.</li>}
            </ul>
            <div className="sc-board-foot">
              <span>Native sidebar view · ~/.ironpet/boards</span>
              <span>Click any item to toggle</span>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}

function AgentsPreview() {
  const [decision, setDecision] = useState<"pending" | "allowed" | "denied">("pending");

  return (
    <div className="story-stage showcase-stage is-ice">
      <div className="story-panel">
        <div className="pet-screen sc-agents">
          <div className="sc-agent-list">
            <div className="sc-agent-row">
              <span className="how-dot is-amber" aria-hidden="true" />
              <div>
                <strong>Claude Code · ironpet</strong>
                <span>{decision === "pending" ? "Waiting for approval" : decision === "allowed" ? "Running npm test…" : "Paused on deny"}</span>
              </div>
              <span className="sc-agent-pet">Ghost</span>
            </div>
            <div className="sc-agent-row">
              <span className="how-dot is-green" aria-hidden="true" />
              <div>
                <strong>Cursor · web</strong>
                <span>Editing UseCaseShowcase.tsx</span>
              </div>
              <span className="sc-agent-pet">Mochi</span>
            </div>
            <div className="sc-agent-row">
              <span className="how-dot is-blue" aria-hidden="true" />
              <div>
                <strong>Codex · api</strong>
                <span>Drafting migration tests</span>
              </div>
              <span className="sc-agent-pet">Panda</span>
            </div>
          </div>

          <div className="how-approval-card">
            <div className="how-approval-head">
              <img src="/icon.png" alt="" width={24} height={24} />
              <div>
                <strong>Claude Code wants to run</strong>
                <span>Approve right beside Ghost or on iPhone</span>
              </div>
            </div>
            <code className="how-approval-cmd">npm test -- --watch=false</code>
            {decision === "pending" ? (
              <div className="how-approval-actions">
                <button type="button" className="how-btn-deny" onClick={() => setDecision("denied")}>
                  Deny <kbd>Esc</kbd>
                </button>
                <button type="button" className="how-btn-allow" onClick={() => setDecision("allowed")}>
                  Allow <kbd>⌘↩</kbd>
                </button>
              </div>
            ) : (
              <div className={`how-approval-result is-${decision}`}>
                <span>
                  {decision === "allowed"
                    ? "Allowed. 24 tests passed in 3.2s."
                    : "Denied. Command blocked, agent notified."}
                </span>
                <button type="button" className="how-btn-reset" onClick={() => setDecision("pending")}>
                  Reset
                </button>
              </div>
            )}
          </div>

          <p className="sc-parallel-note">
            Run parallel pets for parallel tasks. Each repo or branch gets its own companion on screen.
          </p>
        </div>
      </div>
    </div>
  );
}

function BreaksPreview() {
  const [status, setStatus] = useState<"prompt" | "done" | "snoozed">("prompt");
  const [frame, setFrame] = useState(0);
  const [reducedMotion, setReducedMotion] = useState(false);

  useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    setReducedMotion(query.matches);
    const onChange = () => setReducedMotion(query.matches);
    query.addEventListener("change", onChange);
    return () => query.removeEventListener("change", onChange);
  }, []);

  const activeRow = status === "done" ? rows.waving : rows.drinking;

  useEffect(() => {
    setFrame(0);
  }, [activeRow]);

  useEffect(() => {
    if (reducedMotion) return;
    const isLast = frame + 1 >= activeRow.durations.length;
    const dur = activeRow.durations[frame] ?? 0.3;
    const timer = setTimeout(() => setFrame(isLast ? 0 : frame + 1), isLast ? 1100 : dur * 1000);
    return () => clearTimeout(timer);
  }, [activeRow, frame, reducedMotion]);

  const safeFrame = Math.min(frame, activeRow.durations.length - 1);
  const spritePos = cellPosition(
    activeRow.index,
    reducedMotion ? Math.floor(activeRow.durations.length / 2) : safeFrame,
  );

  return (
    <div className="story-stage showcase-stage is-warm">
      <div className="story-panel">
        <div className="pet-screen sc-breaks">
          <div className="sc-breaks-meter">
            <div className="sc-breaks-meter-head">
              <strong>Active keyboard time</strong>
              <span>45 / 45 min</span>
            </div>
            <div className="sc-breaks-bar" aria-hidden="true">
              <span />
            </div>
            <p className="sc-breaks-caption">Pauses automatically when you step away or join a call.</p>
          </div>

          <div className="sc-breaks-pair">
            <div className="sc-breaks-card">
              {status === "prompt" ? (
                <>
                  <strong>Drink some water</strong>
                  <p>Take a sip and rest your eyes for 20 seconds while Ghost drinks along with you.</p>
                  <div className="sc-breaks-actions">
                    <button type="button" className="is-primary" onClick={() => setStatus("done")}>
                      Done
                    </button>
                    <button type="button" onClick={() => setStatus("snoozed")}>
                      Snooze 10 min
                    </button>
                  </div>
                </>
              ) : status === "done" ? (
                <>
                  <strong>Timer reset</strong>
                  <p>Nice work. Next reminder after 45 more minutes of active typing.</p>
                  <div className="sc-breaks-actions">
                    <button type="button" onClick={() => setStatus("prompt")}>
                      Show reminder again
                    </button>
                  </div>
                </>
              ) : (
                <>
                  <strong>Snoozed for 10 minutes</strong>
                  <p>Ghost will tap your shoulder once you finish what you&apos;re typing.</p>
                  <div className="sc-breaks-actions">
                    <button type="button" onClick={() => setStatus("prompt")}>
                      Show reminder again
                    </button>
                  </div>
                </>
              )}
            </div>

            <div className="sc-breaks-sprite" role="img" aria-label="Ghost drinking water with you">
              <span className="sprite" style={{ backgroundPosition: spritePos }} />
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}

export function UseCaseShowcase() {
  const [activeId, setActiveId] = useState<UseCaseId>("prep");
  const [replayKey, setReplayKey] = useState(0);

  const active = useCases.find((u) => u.id === activeId) ?? useCases[0];

  function selectCase(id: UseCaseId) {
    setActiveId(id);
    setReplayKey((k) => k + 1);
  }

  return (
    <div className="showcase-wrap">
      <div className="showcase">
        <ol className="showcase-nav" aria-label="Choose a use case to preview">
          {useCases.map((item) => {
            const isActive = item.id === active.id;
            return (
              <li key={item.id}>
                <button
                  type="button"
                  className={`showcase-tab${isActive ? " is-active" : ""}`}
                  aria-pressed={isActive}
                  onClick={() => selectCase(item.id)}
                >
                  <span className="showcase-num" aria-hidden="true">
                    {item.num}
                  </span>
                  <span className="showcase-tab-copy">
                    <strong>{item.title}</strong>
                    <span>{item.summary}</span>
                  </span>
                </button>
              </li>
            );
          })}
        </ol>

        <div className="showcase-preview" aria-live="polite">
          <div className="showcase-preview-head">
            <div className="showcase-preview-meta">
              <span className="showcase-preview-num">{active.num}</span>
              <h3>{active.title}</h3>
            </div>
            <div className="showcase-preview-actions">
              {active.animated && (
                <button
                  type="button"
                  className="showcase-replay-btn"
                  onClick={() => setReplayKey((k) => k + 1)}
                  aria-label="Replay preview animation"
                >
                  <svg
                    viewBox="0 0 16 16"
                    width="13"
                    height="13"
                    fill="none"
                    stroke="currentColor"
                    strokeWidth="1.7"
                    aria-hidden="true"
                  >
                    <path d="M13.5 8a5.5 5.5 0 1 1-1.45-3.73" strokeLinecap="round" />
                    <path d="M13.5 2.5v2.75H10.75" strokeLinecap="round" strokeLinejoin="round" />
                  </svg>
                  <span>Replay</span>
                </button>
              )}
              <Link className="text-link" href={active.href}>
                {active.docLabel}
              </Link>
            </div>
          </div>

          {active.id === "prep" && (
            <AnimatedStage key={`prep-${replayKey}`} tone="warm" screenClass="pet-brief-screen" replayKey={replayKey}>
              <div className="pet-chat">
                <div className="pet-msg" data-at="0">
                  <div className="pet-bubble">
                    <div className="pet-text">
                      <p>Your call with Maya Chen starts in 10 min. Here&apos;s her Memory page:</p>
                    </div>
                    <div className="pet-attachment" data-at="950" data-until="1600">
                      <svg width="22" height="22" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                        <path d="M14.75 15.25H1.25V.75h13.5zm-12-1.5h10.5V2.25H2.75zm8-3.25h-5.5V9h5.5zm0-3.5h-5.5V5.5h5.5z" />
                      </svg>
                      <svg className="pet-cursor" data-at="300" viewBox="0 0 24 24" aria-hidden="true">
                        <path d="M5 2.5v17l4.4-4.1 2.9 6.3 2.7-1.2-2.9-6.2 6-.3z" />
                      </svg>
                      <span className="pet-attachment-text">
                        <span className="pet-attachment-name">Maya Chen – Memory page</span>
                        <span className="pet-attachment-meta">Person · 3 facts · Linked to Lighthouse</span>
                      </span>
                    </div>
                  </div>
                </div>
              </div>

              <article className="pet-brief" data-at="1200">
                <div className="pet-brief-kicker">Memory · Person</div>
                <div className="pet-brief-title">Maya Chen</div>
                <div className="pet-brief-meta">Linked project: Lighthouse · Editable locally on Mac</div>
                <div className="pet-brief-heading">Open from Design Review</div>
                <div className="pet-brief-box">
                  <p>
                    Maya is waiting on the revised Q3 timeline before Friday, captured from Tuesday&apos;s meeting
                    summary.
                  </p>
                </div>
                <div className="pet-brief-heading">Learned from chat &amp; screen</div>
                <ul>
                  <li>Owns the Lighthouse repository and reviews every release build.</li>
                  <li>Prefers short weekly check-ins over long status docs.</li>
                  <li>Asked that whoever picks up a Lighthouse issue assigns it to themselves.</li>
                </ul>
              </article>
            </AnimatedStage>
          )}

          {active.id === "meetings" && (
            <AnimatedStage key={`meetings-${replayKey}`} tone="blush" screenClass="pet-reply-screen" replayKey={replayKey}>
              <div className="pet-chat">
                <div className="pet-msg">
                  <div className="pet-bubble" data-at="0">
                    <div className="pet-text">
                      <p>
                        Meeting summary ready for Design Review (28 min). You promised to{" "}
                        <mark className="pet-mark" data-at="500" data-until="2400">
                          <strong>send Maya the revised Q3 timeline by Friday</strong>
                        </mark>
                        . I saved 2 items owned by you to Inbox:
                      </p>
                      <blockquote>
                        <p>
                          • Send Maya the revised Q3 timeline · <strong>Due Friday</strong>
                          <br />• Share the load test results with the team
                        </p>
                      </blockquote>
                      <p>Want me to add a reminder automation for Thursday at 2:00 PM?</p>
                    </div>
                  </div>
                </div>

                <div className="pet-msg is-you" data-at="1300">
                  <div className="pet-bubble">
                    <div className="pet-text">
                      <p>Yes, add the reminder</p>
                    </div>
                  </div>
                </div>

                <div className="pet-msg pet-msg-slot">
                  <div className="pet-working" data-at="1800" data-until="2400" aria-hidden="true">
                    <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
                      <circle cx="16" cy="16" r="10" stroke="currentColor" strokeWidth="3.5" strokeOpacity="0.22" />
                      <g className="pet-orbit">
                        <circle cx="25" cy="6" r="4" fill="var(--accent)" />
                      </g>
                    </svg>
                    <span className="pet-working-steps">
                      <span>Saving to automations.json…</span>
                    </span>
                  </div>
                  <div className="pet-bubble" data-at="2400">
                    <div className="pet-text">
                      <p>
                        Reminder set for Thu 14:00{" "}
                        <span className="pet-emoji" data-at="2550">
                          ✅
                        </span>
                      </p>
                    </div>
                  </div>
                </div>
              </div>
            </AnimatedStage>
          )}

          {active.id === "screen" && (
            <AnimatedStage key={`screen-${replayKey}`} tone="ice" screenClass="sc-screen-stage" replayKey={replayKey}>
              <div className="sc-screen-wrap">
                <div className="how-mini-win" data-at="0">
                  <div className="how-mini-bar">
                    <span className="how-lights" aria-hidden="true">
                      <i />
                      <i />
                      <i />
                    </span>
                    <span>Q3 Budget.xlsx · Selected region</span>
                    <kbd>⇧⌥⌘G</kbd>
                  </div>
                  <div className="how-mini-sheet">
                    <div className="how-sheet-row is-head">
                      <span>Line item</span>
                      <span>Sep</span>
                      <span>Oct</span>
                    </div>
                    <div className="how-sheet-row is-focus">
                      <span>Cloud hosting</span>
                      <span>$5,910</span>
                      <span>$7,330 (+24%)</span>
                    </div>
                    <div className="how-sheet-row">
                      <span>Lisbon staging seats</span>
                      <span>$0</span>
                      <span>$1,420 (6 new)</span>
                    </div>
                  </div>
                </div>

                <div className="pet-chat" style={{ marginTop: 14 }}>
                  <div className="pet-msg is-you" data-at="550">
                    <div className="pet-bubble">
                      <div className="pet-text">
                        <p>Why did October hosting jump?</p>
                      </div>
                    </div>
                  </div>
                  <div className="pet-msg" data-at="1150">
                    <div className="pet-bubble">
                      <div className="pet-text">
                        <p>
                          October hosting rose <strong>24% (+$1,420)</strong> because of the 6 Lisbon staging seats added
                          on Oct 4. Everything else in rows 12–18 stayed flat, with no copy-pasting needed.
                        </p>
                      </div>
                    </div>
                  </div>
                </div>
              </div>
            </AnimatedStage>
          )}

          {active.id === "watchers" && (
            <AnimatedStage key={`watchers-${replayKey}`} tone="ice" screenClass="pet-watch-screen" replayKey={replayKey}>
              <div
                className="pet-mac-note"
                data-at="450"
                role="img"
                aria-label="Bubble from Ghost: Vendor pricing changed and added to Inbox"
              >
                <div className="pet-mac-note-icon">
                  <img src="/icon.png" alt="" width={36} height={36} />
                </div>
                <div className="pet-mac-note-body">
                  <div className="pet-mac-note-head">
                    <b>Ghost</b>
                    <small>now</small>
                  </div>
                  <span>Vendor pricing changed: Starter moved to $49/mo (was $39/mo) · Added to Inbox.</span>
                </div>
              </div>

              <article className="pet-plan">
                <div className="pet-plan-title">
                  <div className="pet-plan-name">Vendor pricing watcher</div>
                  <span className="pet-plan-status">Script · 6h</span>
                  <span className="pet-switch" aria-hidden="true">
                    <span />
                  </span>
                </div>
                <p className="pet-plan-meta">
                  <svg width="15" height="15" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                    <path d="M6.25 2.75h3.5V.25h1.5v2.5h4V15H.75V2.75h4V.25h1.5zm-4 10.75h11.5V4.25h-2.5v2.5h-1.5v-2.5h-3.5v2.5h-1.5v-2.5h-2.5z" />
                  </svg>
                  <span>HTTP GET · Compares with last run</span>
                  <span>Next Tue, 14:30</span>
                </p>
                <div className="pet-plan-details">
                  <p className="pet-plan-description">
                    Check the vendor pricing page, add an Inbox item and pop a bubble only when a plan changes.
                  </p>
                  <p className="pet-plan-note">Saved in ~/.ironpet/automations.json · Runs locally on Mac</p>
                </div>
                <div className="pet-plan-footer">
                  <span className="pet-plan-btn is-ghost">Hide details</span>
                  <span className="pet-plan-actions">
                    <span className="pet-plan-btn is-filled">Edit automation</span>
                    <span className="pet-plan-btn">Ask Ghost</span>
                  </span>
                </div>
              </article>
            </AnimatedStage>
          )}

          {active.id === "dashboards" && <DashboardPreview />}
          {active.id === "agents" && <AgentsPreview />}
          {active.id === "breaks" && <BreaksPreview />}
        </div>
      </div>

      <p className="showcase-caption">Examples use made-up names and data.</p>
    </div>
  );
}
