"use client";

import { useEffect, useState, type ReactNode } from "react";
import { rows, sheet, type Row } from "@/components/ghost/atlas";

type StepId = "ask" | "sees" | "remember" | "acts" | "charge";

type Bullet = {
  tone: "blue" | "peach" | "violet";
  icon:
    | "mic"
    | "eye"
    | "crop"
    | "shield"
    | "phone"
    | "book"
    | "wave"
    | "folder"
    | "terminal"
    | "pen"
    | "radar"
    | "pause"
    | "key"
    | "spark";
  text: string;
};

type Step = {
  id: StepId;
  title: string;
  summary: string;
  aura: "ask" | "sees" | "remember" | "acts" | "charge";
  spriteRow: Row;
  bullets: Bullet[];
};

const steps: Step[] = [
  {
    id: "ask",
    title: "Ask",
    summary: "Click Ghost, press ⌥⌘G, or say \"Hey Ghost\" on your Mac or iPhone.",
    aura: "ask",
    spriteRow: rows.waving,
    bullets: [
      { tone: "blue", icon: "mic", text: "Talk hands-free or type in any window" },
      { tone: "peach", icon: "spark", text: "Runs on the model or coding agent you pick" },
      { tone: "violet", icon: "phone", text: "Pick up the same chat from your iPhone" },
    ],
  },
  {
    id: "sees",
    title: "It sees",
    summary: "Reads your front window or a region you drag when you ask, never behind your back.",
    aura: "sees",
    spriteRow: rows.review,
    bullets: [
      { tone: "blue", icon: "eye", text: "Press ⇧⌥⌘G to ask about the active window" },
      { tone: "peach", icon: "crop", text: "Drag around any chart, email, or error" },
      { tone: "violet", icon: "shield", text: "Redacts secrets locally; screen capture stays opt-in" },
    ],
  },
  {
    id: "remember",
    title: "It remembers",
    summary: "Context from past chats and meetings stays as plain files on your Mac.",
    aura: "remember",
    spriteRow: rows.working,
    bullets: [
      { tone: "blue", icon: "book", text: "Learns people, projects and promises" },
      { tone: "peach", icon: "wave", text: "Records meetings locally with speaker labels" },
      { tone: "violet", icon: "folder", text: "Editable Markdown in ~/.ironpet" },
    ],
  },
  {
    id: "acts",
    title: "It acts",
    summary: "Tracks coding agents, drafts replies in any app, and runs quiet watchers.",
    aura: "acts",
    spriteRow: rows.jumping,
    bullets: [
      { tone: "blue", icon: "terminal", text: "Watches Claude Code, Cursor and Codex live" },
      { tone: "peach", icon: "pen", text: "Drafts replies in place with ⌃⌥R" },
      { tone: "violet", icon: "radar", text: "Runs PR, CI and URL checks in the background" },
    ],
  },
  {
    id: "charge",
    title: "You stay in charge",
    summary: "It asks before it runs a command, edits a file, or sends a message.",
    aura: "charge",
    spriteRow: rows.waiting,
    bullets: [
      { tone: "blue", icon: "pause", text: "Every command pauses for Allow or Deny" },
      { tone: "peach", icon: "phone", text: "Approve from beside Ghost or your iPhone" },
      { tone: "violet", icon: "key", text: "Keys stay in Apple Keychain, never our cloud" },
    ],
  },
];

function BulletIcon({ icon }: { icon: Bullet["icon"] }) {
  switch (icon) {
    case "mic":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <rect x="6" y="2.25" width="4" height="6.5" rx="2" />
          <path d="M3.75 7.5a4.25 4.25 0 0 0 8.5 0M8 11.75v2" />
        </svg>
      );
    case "eye":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <path d="M1.75 8s2.25-4 6.25-4 6.25 4 6.25 4-2.25 4-6.25 4-6.25-4-6.25-4Z" />
          <circle cx="8" cy="8" r="1.75" />
        </svg>
      );
    case "crop":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <path d="M4.5 2v9.5H14M2 4.5h9.5V14" />
        </svg>
      );
    case "shield":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <path d="M8 1.75 13 3.75v4c0 3-2.1 5.25-5 6.5-2.9-1.25-5-3.5-5-6.5v-4L8 1.75Z" />
        </svg>
      );
    case "spark":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <path d="M8 2.25 9.35 6.65 13.75 8 9.35 9.35 8 13.75 6.65 9.35 2.25 8 6.65 6.65 8 2.25Z" />
        </svg>
      );
    case "phone":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <rect x="4.5" y="1.75" width="7" height="12.5" rx="1.75" />
          <path d="M7.25 11.75h1.5" />
        </svg>
      );
    case "book":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <path d="M2.5 3.25A1.75 1.75 0 0 1 4.25 1.5H13v11.25H4.25A1.75 1.75 0 0 0 2.5 14.5V3.25Z" />
          <path d="M2.5 12.75A1.75 1.75 0 0 1 4.25 11H13" />
        </svg>
      );
    case "wave":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round">
          <path d="M3 6.75v2.5M6.25 4.25v7.5M9.75 5.5v5M13 6.75v2.5" />
        </svg>
      );
    case "folder":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <path d="M2 4.5a1.5 1.5 0 0 1 1.5-1.5h2.6l1.3 1.5h5.1A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5v-7Z" />
        </svg>
      );
    case "terminal":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <rect x="2" y="2.75" width="12" height="10.5" rx="2" />
          <path d="M5 6.5 7 8 5 9.5M8.5 9.5h2.5" />
        </svg>
      );
    case "pen":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <path d="m10.75 2.75 2.5 2.5-7 7H3.75v-2.5l7-7Z" />
        </svg>
      );
    case "radar":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round">
          <circle cx="8" cy="8" r="5.5" />
          <circle cx="8" cy="8" r="2.25" />
          <path d="M8 8 11.5 4.5" />
        </svg>
      );
    case "pause":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round">
          <path d="M6 4.25v7.5M10 4.25v7.5" />
        </svg>
      );
    case "key":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
          <circle cx="5.5" cy="8" r="2.75" />
          <path d="M8.25 8h5.5M11.75 8v2" />
        </svg>
      );
  }
}

function StepSprite({ row }: { row: Row }) {
  const [frame, setFrame] = useState(0);

  useEffect(() => {
    const prefersReduced =
      typeof window !== "undefined" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (prefersReduced) return;

    let idx = 0;
    let timer: ReturnType<typeof setTimeout>;
    const tick = () => {
      const ms = Math.max(120, Math.round((row.durations[idx] ?? 0.16) * 1000));
      timer = setTimeout(() => {
        idx = (idx + 1) % row.durations.length;
        setFrame(idx);
        tick();
      }, ms);
    };
    tick();
    return () => clearTimeout(timer);
  }, [row]);

  const spriteScale = 0.44;
  const w = 192 * spriteScale;
  const h = 208 * spriteScale;
  const bgW = 1536 * spriteScale;
  const bgH = 2704 * spriteScale;

  return (
    <span
      className="how-aura-sprite"
      aria-hidden="true"
      style={{
        width: `${w}px`,
        height: `${h}px`,
        backgroundImage: `url(${sheet.src})`,
        backgroundSize: `${bgW}px ${bgH}px`,
        backgroundPosition: `${-frame * w}px ${-row.index * h}px`,
      }}
    />
  );
}

function MiniCard({
  label,
  time,
  children,
}: {
  label: string;
  time: string;
  children: ReactNode;
}) {
  return (
    <div className="how-mini-card">
      <div className="how-mini-card-head">
        <span className="how-mini-card-brand">
          <img src="/icon.png" alt="" width={16} height={16} />
          <span>{label}</span>
        </span>
        <span className="how-mini-card-time">{time}</span>
      </div>
      <div className="how-mini-card-rows">{children}</div>
    </div>
  );
}

export function HowItWorks() {
  const [activeId, setActiveId] = useState<StepId>("sees");
  const [approval, setApproval] = useState<"pending" | "allowed" | "denied">("pending");

  return (
    <div className="how-cards" role="region" aria-label="How ironpet works in five steps">
      {steps.map((step, index) => {
        const isActive = step.id === activeId;
        return (
          <article
            key={step.id}
            className={`how-card how-card-${step.aura}${isActive ? " is-active" : ""}`}
            onClick={() => {
              if (!isActive) setActiveId(step.id);
            }}
          >
            <div className="how-card-inner">
              <button
                type="button"
                className="how-card-head"
                aria-expanded={isActive}
                onClick={(e) => {
                  e.stopPropagation();
                  setActiveId(step.id);
                }}
              >
                <h3 className="how-card-title">{step.title}</h3>
                <p className="how-card-summary">{step.summary}</p>
              </button>

              {isActive ? (
                <div className="how-card-expanded">
                  <ul className="how-card-bullets">
                    {step.bullets.map((b) => (
                      <li key={b.text}>
                        <span className={`how-bullet-icon is-${b.tone}`} aria-hidden="true">
                          <BulletIcon icon={b.icon} />
                        </span>
                        <span>{b.text}</span>
                      </li>
                    ))}
                  </ul>

                  <div className="how-card-stage">
                    {step.id === "ask" && (
                      <MiniCard label="Voice → Ghost" time="10:50">
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-warm" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>Prep Maya&apos;s brief &amp; check Claude</strong>
                            <span>On-device Whisper · 0.3s</span>
                          </div>
                          <span className="how-mini-pill is-warm">Local</span>
                        </div>
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-muted" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>Active context attached</strong>
                            <span>Front window · Lighthouse repo</span>
                          </div>
                          <span className="how-mini-pill">Ready</span>
                        </div>
                      </MiniCard>
                    )}

                    {step.id === "sees" && (
                      <MiniCard label="Screen → Ghost" time="10:50">
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-warm" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>Q3 Budget.xlsx · Selected region</strong>
                            <span>Cloud hosting +24% highlighted</span>
                          </div>
                          <span className="how-mini-pill is-warm">Shared</span>
                        </div>
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-muted" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>API keys &amp; passwords</strong>
                            <span>Redacted locally before sending</span>
                          </div>
                          <span className="how-mini-pill">Skipped</span>
                        </div>
                      </MiniCard>
                    )}

                    {step.id === "remember" && (
                      <MiniCard label="Memory → ~/.ironpet" time="10:50">
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-warm" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>Maya Chen · Q3 timeline</strong>
                            <span>From Tue Design Review</span>
                          </div>
                          <span className="how-mini-pill is-warm">Loaded</span>
                        </div>
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-muted" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>Private scratch notes</strong>
                            <span>Excluded from Memory</span>
                          </div>
                          <span className="how-mini-pill">Skipped</span>
                        </div>
                      </MiniCard>
                    )}

                    {step.id === "acts" && (
                      <MiniCard label="Agents → 2 active" time="10:50">
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-green" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>Claude Code · demo-app</strong>
                            <span>24 login tests passed</span>
                          </div>
                          <span className="how-mini-pill is-green">Done</span>
                        </div>
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-warm" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>Mail reply · Sam Rivera</strong>
                            <span>Draft ready in composer</span>
                          </div>
                          <span className="how-mini-pill is-warm">Drafted</span>
                        </div>
                      </MiniCard>
                    )}

                    {step.id === "charge" && (
                      <MiniCard label="Approval → Paused" time="10:50">
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-warm" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <code>$ npm test -- login</code>
                            <span>
                              {approval === "pending"
                                ? "Claude Code · Waiting for your yes"
                                : approval === "allowed"
                                  ? "Allowed · Running with your approval"
                                  : "Denied · Nothing ran"}
                            </span>
                          </div>
                          {approval === "pending" ? (
                            <span className="how-mini-actions" onClick={(e) => e.stopPropagation()}>
                              <button
                                type="button"
                                className="how-mini-btn is-allow"
                                onClick={() => setApproval("allowed")}
                              >
                                Allow
                              </button>
                              <button
                                type="button"
                                className="how-mini-btn"
                                onClick={() => setApproval("denied")}
                              >
                                Deny
                              </button>
                            </span>
                          ) : (
                            <button
                              type="button"
                              className="how-mini-btn"
                              onClick={(e) => {
                                e.stopPropagation();
                                setApproval("pending");
                              }}
                            >
                              Reset
                            </button>
                          )}
                        </div>
                        <div className="how-mini-row">
                          <span className="how-mini-glyph is-muted" aria-hidden="true">
                            <i />
                            <i />
                            <i />
                          </span>
                          <div className="how-mini-copy">
                            <strong>iPhone mirror</strong>
                            <span>Same Allow / Deny card in pocket</span>
                          </div>
                          <span className="how-mini-pill">Synced</span>
                        </div>
                      </MiniCard>
                    )}
                  </div>
                </div>
              ) : (
                <div className="how-card-collapsed-visual" aria-hidden="true">
                  <div className="how-aura-blob is-left" />
                  <div className="how-aura-blob is-right" />
                  <div className="how-aura-rings">
                    <span />
                    <span />
                    <span />
                  </div>
                  <StepSprite row={step.spriteRow} />
                </div>
              )}
            </div>

            {index < steps.length - 1 && <span className="how-card-bridge" aria-hidden="true" />}
          </article>
        );
      })}
    </div>
  );
}
