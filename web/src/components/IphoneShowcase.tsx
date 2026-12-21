"use client";

import { trackEvent } from "@/lib/analytics";
import Link from "next/link";
import { useEffect, useState } from "react";
import { AppStoreBadge } from "@/components/AppStoreBadge";
import { rows, sheet } from "@/components/ghost/atlas";

type PhoneMode = "paired" | "standalone";
type Decision = "pending" | "allowed" | "denied";

const features = [
  {
    tone: "blue",
    icon: "check",
    title: "Approvals",
    body: "Allow or Deny agent commands and answer questions wherever you are.",
  },
  {
    tone: "violet",
    icon: "mic",
    title: "Chat and voice",
    body: "Pick up the open chat on your Mac, or talk hands-free from the Action button.",
  },
  {
    tone: "amber",
    icon: "inbox",
    title: "Inbox and meetings",
    body: "Clear follow-ups, read summaries and record in-person meetings from your phone.",
  },
  {
    tone: "teal",
    icon: "island",
    title: "Widgets & Live Activities",
    body: "See whether your agents need you right in the Dynamic Island.",
  },
] as const;

function FeatureIcon({ icon }: { icon: (typeof features)[number]["icon"] }) {
  switch (icon) {
    case "check":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round">
          <path d="M8 1.75 13 3.75v4c0 3-2.1 5.25-5 6.5-2.9-1.25-5-3.5-5-6.5v-4L8 1.75Z" />
          <path d="m5.75 8.1 1.55 1.55 3-3.1" />
        </svg>
      );
    case "mic":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <rect x="6" y="2.25" width="4" height="6.5" rx="2" />
          <path d="M3.75 7.5a4.25 4.25 0 0 0 8.5 0M8 11.75v2" />
        </svg>
      );
    case "inbox":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <path d="M2.25 8.75h3l1.25 2h3l1.25-2h3M3.5 3.25h9l1.25 5.5v4H2.25v-4l1.25-5.5Z" />
        </svg>
      );
    case "island":
      return (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <rect x="2" y="4.5" width="12" height="7" rx="3.5" />
          <circle cx="5.5" cy="8" r="1.25" fill="currentColor" stroke="none" />
          <path d="M8.5 8h2.75" />
        </svg>
      );
  }
}

function PocketPet({ mode }: { mode: PhoneMode }) {
  const row = mode === "standalone" ? rows.jumping : rows.waving;
  const [frame, setFrame] = useState(0);

  useEffect(() => {
    const reduced = typeof window !== "undefined" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (reduced) return;

    let idx = 0;
    let timer: ReturnType<typeof setTimeout>;
    const tick = () => {
      const isLast = idx + 1 >= row.durations.length;
      const ms = Math.max(120, Math.round((isLast ? 0.95 : row.durations[idx] ?? 0.16) * 1000));
      timer = setTimeout(() => {
        idx = (idx + 1) % row.durations.length;
        setFrame(idx);
        tick();
      }, ms);
    };
    tick();
    return () => clearTimeout(timer);
  }, [row]);

  const s = 0.34;
  const w = 192 * s;
  const h = 208 * s;

  return (
    <span
      className="iphone-pet-sprite"
      aria-hidden="true"
      style={{
        width: `${w}px`,
        height: `${h}px`,
        backgroundImage: `url(${sheet.src})`,
        backgroundSize: `${1536 * s}px ${2704 * s}px`,
        backgroundPosition: `${-(frame % row.durations.length) * w}px ${-row.index * h}px`,
      }}
    />
  );
}

export function IphoneShowcase() {
  const [mode, setMode] = useState<PhoneMode>("paired");
  const [decision, setDecision] = useState<Decision>("pending");

  return (
    <div className="iphone-banner">
      <div className="iphone-copy">
        <h2 id="iphone-title">Your companion, now in your pocket</h2>
        <p className="iphone-lede">
          Stay connected to your pet when you step away from your desk. Today it talks directly to your Mac over Wi-Fi
          or Tailscale with no ironpet cloud and no account.
        </p>

        <div className="iphone-soon-card">
          <div className="iphone-soon-head">
            <span className="iphone-soon-badge">Coming soon · No laptop needed</span>
          </div>
          <p className="iphone-soon-copy">
            <strong>Run your pet directly on iPhone as its own agent.</strong> Keep local Memory, Inbox, voice, and
            connected apps right on your phone, even without a Mac.
          </p>
        </div>

        <ul className="iphone-points">
          {features.map((item) => (
            <li key={item.title} className="iphone-point-card">
              <span className={`iphone-point-icon is-${item.tone}`} aria-hidden="true">
                <FeatureIcon icon={item.icon} />
              </span>
              <div>
                <strong>{item.title}</strong>
                <span>{item.body}</span>
              </div>
            </li>
          ))}
        </ul>

        <div className="iphone-actions">
          <AppStoreBadge />
          <Link className="text-link" href="/docs/iphone/">
            How pairing works
          </Link>
        </div>
        <p className="iphone-note">
          Pairs with ironpet on your Mac today. No Mac yet? Tap Try the demo in the app to explore with sample data.
        </p>
      </div>

      <div className="iphone-visual">
        {/* Ambient graphic studio orbs */}
        <div className="iphone-orb is-blue" aria-hidden="true" />
        <div className="iphone-orb is-peach" aria-hidden="true" />

        {/* Interactive mode switcher above the phone */}
        <div className="iphone-mode-switch" role="tablist" aria-label="Preview iPhone modes">
          <button
            type="button"
            role="tab"
            aria-selected={mode === "paired"}
            className={mode === "paired" ? "is-active" : undefined}
            onClick={() => {
              trackEvent("demo_interact", { demo: "iphone", item: "paired" });
              setMode("paired");
            }}
          >
            Paired with Mac
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={mode === "standalone"}
            className={mode === "standalone" ? "is-active" : undefined}
            onClick={() => {
              trackEvent("demo_interact", { demo: "iphone", item: "standalone" });
              setMode("standalone");
            }}
          >
            On-phone agent <span className="iphone-mode-tag">Soon</span>
          </button>
        </div>

        <div className="iphone-stage-wrap">
          {/* Floating Dynamic Island Live Activity graphic */}
          <div className="iphone-float-island" aria-hidden="true">
            <img src="/icon.png" alt="" width={18} height={18} />
            <span>{mode === "standalone" ? "Phone agent · Active" : "Ghost · Listening"}</span>
            <span className="iphone-float-wave">
              <i />
              <i />
              <i />
              <i />
            </span>
          </div>

          {/* Floating animated Ghost companion chip */}
          <div className="iphone-float-pet" aria-hidden="true">
            <PocketPet mode={mode} />
            <div>
              <strong>{mode === "standalone" ? "No Mac needed" : "Zero cloud"}</strong>
              <span>{mode === "standalone" ? "Runs directly on iPhone" : "Wi-Fi or Tailscale"}</span>
            </div>
          </div>

          <div className={`iphone-frame${mode === "standalone" ? " is-standalone" : ""}`}>
            <span className="iphone-button is-action" />
            <span className="iphone-button is-volume-up" />
            <span className="iphone-button is-volume-down" />
            <span className="iphone-button is-side" />
            <span className="iphone-button is-camera" />
            <div className="iphone-screen">
              <div className="iphone-status">
                <span>9:41</span>
                <span className="iphone-status-icons" aria-hidden="true">
                  <svg viewBox="0 0 18 12" width="17" height="11">
                    <rect x="0" y="8" width="3" height="4" rx="1" />
                    <rect x="5" y="5.5" width="3" height="6.5" rx="1" />
                    <rect x="10" y="3" width="3" height="9" rx="1" />
                    <rect x="15" y="0" width="3" height="12" rx="1" />
                  </svg>
                  <svg viewBox="0 0 26 12" width="24" height="11">
                    <rect x="0.5" y="0.5" width="22" height="11" rx="3.5" fill="none" stroke="currentColor" opacity="0.4" />
                    <rect x="2" y="2" width="17" height="8" rx="2" />
                    <rect x="24" y="4" width="1.5" height="4" rx="0.75" opacity="0.4" />
                  </svg>
                </span>
              </div>
              <div className="iphone-island" />

              {mode === "paired" ? (
                <>
                  <div className="iphone-app-head">
                    <img src="/icon.png" alt="" width={30} height={30} />
                    <div>
                      <strong>Ghost</strong>
                      <span>{decision === "pending" ? "1 agent needs you" : "All agents clear"}</span>
                    </div>
                  </div>
                  <div className="iphone-card">
                    <span className="iphone-card-label">Claude Code wants to run</span>
                    <code>npm test -- --watch=false</code>
                    {decision === "pending" ? (
                      <div className="iphone-card-buttons">
                        <button type="button" className="is-deny" onClick={() => setDecision("denied")}>
                          Deny
                        </button>
                        <button type="button" className="is-allow" onClick={() => setDecision("allowed")}>
                          Allow
                        </button>
                      </div>
                    ) : (
                      <div className={`iphone-decision is-${decision}`}>
                        <span>{decision === "allowed" ? "Allowed ✓ · 24 passed" : "Denied · Stopped"}</span>
                        <button type="button" onClick={() => setDecision("pending")}>
                          Reset
                        </button>
                      </div>
                    )}
                  </div>
                  <span className="iphone-group-title">Today</span>
                  <div className="iphone-list">
                    <div className="iphone-row">
                      <span className="iphone-dot" />
                      <div>
                        <strong>Reply to Maya</strong>
                        <span>From your Q3 launch meeting</span>
                      </div>
                    </div>
                    <div className="iphone-row">
                      <span className="iphone-dot is-green" />
                      <div>
                        <strong>CI passed on main</strong>
                        <span>Watcher · 2 min ago</span>
                      </div>
                    </div>
                    <div className="iphone-row">
                      <span className="iphone-dot is-orange" />
                      <div>
                        <strong>Design review at 14:00</strong>
                        <span>Brief ready</span>
                      </div>
                    </div>
                  </div>
                  <span className="iphone-group-title">Agents</span>
                  <div className="iphone-list">
                    <div className="iphone-row">
                      <span className={`iphone-dot ${decision === "allowed" ? "is-green" : "is-orange"}`} />
                      <div>
                        <strong>Claude Code · ironpet</strong>
                        <span>
                          {decision === "pending"
                            ? "Waiting for you"
                            : decision === "allowed"
                              ? "24 tests passed"
                              : "Paused on deny"}
                        </span>
                      </div>
                    </div>
                    <div className="iphone-row">
                      <span className="iphone-dot is-green" />
                      <div>
                        <strong>Codex · web</strong>
                        <span>Editing page.tsx</span>
                      </div>
                    </div>
                  </div>
                </>
              ) : (
                <>
                  <div className="iphone-app-head">
                    <img src="/icon.png" alt="" width={30} height={30} />
                    <div>
                      <strong>Ghost · On iPhone</strong>
                      <span>Standalone agent · No Mac</span>
                    </div>
                  </div>
                  <div className="iphone-standalone-pill">
                    <span className="iphone-dot is-green" />
                    <span>Running directly on phone · Keychain key</span>
                  </div>
                  <div className="iphone-chat-stack">
                    <div className="iphone-msg-you">
                      Prep Maya&apos;s call and add a Friday reminder for the Q3 timeline.
                    </div>
                    <div className="iphone-msg-pet">
                      <div className="iphone-tool-chips">
                        <span>Memory</span>
                        <span>Calendar</span>
                        <span>Inbox</span>
                      </div>
                      <p>
                        Done. Maya&apos;s Lighthouse notes are pinned for 11:00 and your Friday reminder is saved to
                        Inbox.
                      </p>
                    </div>
                  </div>
                  <span className="iphone-group-title">On-device tools</span>
                  <div className="iphone-list">
                    <div className="iphone-row">
                      <span className="iphone-dot" />
                      <div>
                        <strong>Local Memory &amp; Inbox</strong>
                        <span>Syncs whenever Mac is back</span>
                      </div>
                    </div>
                    <div className="iphone-row">
                      <span className="iphone-dot is-green" />
                      <div>
                        <strong>Mail, Calendar &amp; Voice</strong>
                        <span>Asks before sending anything</span>
                      </div>
                    </div>
                  </div>
                </>
              )}

              <div className="iphone-tabs" aria-hidden="true">
                <span className={mode === "paired" ? "is-active" : undefined}>
                  <svg viewBox="0 0 24 24">
                    <circle cx="12" cy="13" r="7" />
                    <path d="M6.5 8 5 3.5l4.5 2.5M17.5 8 19 3.5l-4.5 2.5" />
                  </svg>
                  Pet
                </span>
                <span className={mode === "standalone" ? "is-active" : undefined}>
                  <svg viewBox="0 0 24 24">
                    <path d="M4 5.5h16v10H10l-4.5 3.5v-3.5H4z" />
                  </svg>
                  Chat
                </span>
                <span>
                  <svg viewBox="0 0 24 24">
                    <path d="M3.5 13.5 6 5h12l2.5 8.5V19h-17zM3.5 13.5h5l1 2.5h5l1-2.5h5" />
                  </svg>
                  Inbox
                </span>
                <span>
                  <svg viewBox="0 0 24 24">
                    <rect x="3.5" y="4.5" width="17" height="15" rx="2.5" />
                    <path d="m7.5 9.5 3 2.5-3 2.5M12.5 15h4" />
                  </svg>
                  Agents
                </span>
                <span>
                  <svg viewBox="0 0 24 24">
                    <circle cx="5.5" cy="12" r="1.2" />
                    <circle cx="12" cy="12" r="1.2" />
                    <circle cx="18.5" cy="12" r="1.2" />
                  </svg>
                  More
                </span>
              </div>
              <div className="iphone-home-indicator" />
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}
