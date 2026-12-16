"use client";

import Link from "next/link";
import { useState } from "react";

type StepId = "ask" | "remember" | "background" | "charge";

type Step = {
  id: StepId;
  num: string;
  title: string;
  summary: string;
  bullets: string[];
  docHref: string;
  docLabel: string;
};

const steps: Step[] = [
  {
    id: "ask",
    num: "01",
    title: "Ask or summon",
    summary: "Click Ghost, press ⇧⌥⌘G to ask about your screen, or talk hands-free on Mac or iPhone.",
    bullets: [
      "Press ⇧⌥⌘G to ask about your front window, or drag around any chart, email or form.",
      "Click Ghost to chat, dictate into any app, or trigger voice mode from your iPhone Action button.",
      "Zero copy-pasting — your pet sees only what you explicitly share.",
    ],
    docHref: "/docs/screen/",
    docLabel: "Screen help & voice",
  },
  {
    id: "remember",
    num: "02",
    title: "It remembers locally",
    summary: "Builds plain, editable Memory pages for every person, project, and preference right on your Mac.",
    bullets: [
      "Learns who leads each project, what you promised, and how you prefer replies written.",
      "Every page is plain and editable — rename, merge, inspect sources, or delete anytime.",
      "Stored locally in ~/.ironpet on your Mac, never synced to an ironpet cloud.",
    ],
    docHref: "/docs/memory/",
    docLabel: "How Memory works",
  },
  {
    id: "background",
    num: "03",
    title: "It works in the background",
    summary: "Summarizes calls into Inbox items, runs URL/GitHub/command watchers, and tracks coding agents.",
    bullets: [
      "Turns Zoom, Teams, Slack or room recordings into clean notes and Inbox follow-ups.",
      "Runs scheduled URL, GitHub, email or script watchers and pops a bubble only when something changes.",
      "Tracks Claude Code, Cursor, Codex, Gemini CLI, Copilot and Pi without slowing them down.",
    ],
    docHref: "/docs/automations/",
    docLabel: "Automations & Inbox",
  },
  {
    id: "charge",
    num: "04",
    title: "You stay in charge",
    summary: "Risky commands and actions pause for Allow / Deny right beside your pet (or on your iPhone). Press Esc to cancel.",
    bullets: [
      "Command and edit approvals appear right next to Ghost — hit ⌘↩ to allow or Esc to cancel.",
      "Away from your desk? Answer the exact same Allow / Deny card from the iPhone app.",
      "Voice, meetings, screen help, Telegram and iPhone sync all stay off until you turn them on.",
    ],
    docHref: "/docs/privacy/",
    docLabel: "Privacy & permissions",
  },
];

export function HowItWorks() {
  const [activeId, setActiveId] = useState<StepId>("ask");
  const [approvalState, setApprovalState] = useState<"pending" | "allowed" | "denied">("pending");

  const active = steps.find((s) => s.id === activeId) ?? steps[0];

  function selectStep(id: StepId) {
    setActiveId(id);
    if (id === "charge") setApprovalState("pending");
  }

  return (
    <div className="how-layout">
      <ol className="how-steps" aria-label="How ironpet works">
        {steps.map((step) => {
          const isActive = step.id === active.id;
          return (
            <li key={step.id} className={`how-step${isActive ? " is-active" : ""}`}>
              <button
                type="button"
                className="how-step-trigger"
                aria-expanded={isActive}
                onClick={() => selectStep(step.id)}
              >
                <span className="how-step-num" aria-hidden="true">
                  {step.num}
                </span>
                <span className="how-step-copy">
                  <strong>{step.title}</strong>
                  <span>{step.summary}</span>
                </span>
              </button>
              {isActive && (
                <div className="how-step-detail">
                  <ul>
                    {step.bullets.map((bullet) => (
                      <li key={bullet}>{bullet}</li>
                    ))}
                  </ul>
                  <Link className="text-link" href={step.docHref}>
                    {step.docLabel}
                  </Link>
                </div>
              )}
            </li>
          );
        })}
      </ol>

      <div className="how-stage" aria-live="polite">
        <div className="how-stage-head">
          <span className="how-stage-badge">Step {active.num}</span>
          <span className="how-stage-title">{active.title}</span>
        </div>

        <div className="how-stage-body">
          {active.id === "ask" && (
            <div className="how-visual how-visual-ask">
              <div className="how-mini-win">
                <div className="how-mini-bar">
                  <span className="how-lights" aria-hidden="true">
                    <i />
                    <i />
                    <i />
                  </span>
                  <span>Q3 Budget.xlsx</span>
                  <kbd>⇧⌥⌘G</kbd>
                </div>
                <div className="how-mini-sheet">
                  <div className="how-sheet-row is-head">
                    <span>Category</span>
                    <span>Sep</span>
                    <span>Oct</span>
                  </div>
                  <div className="how-sheet-row is-focus">
                    <span>Cloud hosting</span>
                    <span>$5,910</span>
                    <span>$7,330 (+24%)</span>
                  </div>
                  <div className="how-sheet-row">
                    <span>Design tools</span>
                    <span>$1,140</span>
                    <span>$1,140</span>
                  </div>
                </div>
              </div>

              <div className="how-prompt-card">
                <div className="how-prompt-q">
                  <span className="how-tag">You</span>
                  <span>Why did October jump?</span>
                </div>
                <div className="how-prompt-a">
                  <img src="/icon.png" alt="" width={22} height={22} />
                  <span>
                    Hosting rose <strong>24% (+$1,420)</strong> in October, mostly from the 6 Lisbon staging seats added
                    Oct 4.
                  </span>
                </div>
              </div>
            </div>
          )}

          {active.id === "remember" && (
            <div className="how-visual how-visual-memory">
              <div className="how-memory-card">
                <div className="how-memory-top">
                  <div>
                    <span className="how-memory-kicker">Memory · Person</span>
                    <h3>Maya Chen</h3>
                  </div>
                  <span className="how-pill-local">~/.ironpet</span>
                </div>
                <div className="how-memory-tags">
                  <span>Project: Lighthouse</span>
                  <span>Editable locally</span>
                </div>
                <ul className="how-memory-facts">
                  <li>Owns the Lighthouse release calendar and signs off on builds.</li>
                  <li>Prefers short bulleted updates over long status docs.</li>
                  <li>Waiting on the revised Q3 timeline before Friday.</li>
                </ul>
                <div className="how-memory-foot">
                  <span>Sources: Design Review · 2 chats</span>
                  <span>Edit · Merge · Delete</span>
                </div>
              </div>
            </div>
          )}

          {active.id === "background" && (
            <div className="how-visual how-visual-bg">
              <div className="how-feed">
                <div className="how-feed-item">
                  <span className="how-dot is-blue" aria-hidden="true" />
                  <div>
                    <strong>Design Review · Summary saved</strong>
                    <span>2 action items added to Inbox · summary.md written locally</span>
                  </div>
                  <span className="how-time">2m</span>
                </div>
                <div className="how-feed-item">
                  <span className="how-dot is-amber" aria-hidden="true" />
                  <div>
                    <strong>Vendor pricing watcher</strong>
                    <span>Starter plan changed from $39 to $49/mo · Bubble shown</span>
                  </div>
                  <span className="how-time">18m</span>
                </div>
                <div className="how-feed-item">
                  <span className="how-dot is-green" aria-hidden="true" />
                  <div>
                    <strong>Claude Code · ironpet</strong>
                    <span>Running test suite · 42 passed, 0 failed</span>
                  </div>
                  <span className="how-time">Live</span>
                </div>
              </div>
            </div>
          )}

          {active.id === "charge" && (
            <div className="how-visual how-visual-charge">
              <div className="how-approval-card">
                <div className="how-approval-head">
                  <img src="/icon.png" alt="" width={24} height={24} />
                  <div>
                    <strong>Claude Code wants to run a command</strong>
                    <span>Paused beside Ghost · synced to iPhone</span>
                  </div>
                </div>
                <code className="how-approval-cmd">git push origin feat/auth-refresh</code>

                {approvalState === "pending" ? (
                  <div className="how-approval-actions">
                    <button
                      type="button"
                      className="how-btn-deny"
                      onClick={() => setApprovalState("denied")}
                    >
                      Deny <kbd>Esc</kbd>
                    </button>
                    <button
                      type="button"
                      className="how-btn-allow"
                      onClick={() => setApprovalState("allowed")}
                    >
                      Allow <kbd>⌘↩</kbd>
                    </button>
                  </div>
                ) : (
                  <div className={`how-approval-result is-${approvalState}`}>
                    <span>
                      {approvalState === "allowed"
                        ? "Allowed — command ran with your explicit approval."
                        : "Denied — nothing ran, and the agent stopped cleanly."}
                    </span>
                    <button
                      type="button"
                      className="how-btn-reset"
                      onClick={() => setApprovalState("pending")}
                    >
                      Reset
                    </button>
                  </div>
                )}
              </div>
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
