"use client";

import Link from "next/link";
import { useEffect, useState } from "react";
import { rows, sheet, type Row } from "@/components/ghost/atlas";
import { trackEvent } from "@/lib/analytics";

type UseCaseId =
  | "prep"
  | "meetings"
  | "voice"
  | "reply"
  | "chat"
  | "alerts"
  | "dashboards"
  | "agents"
  | "breaks";

type Phase = "notify" | "gliding" | "clicking" | "open";

type UseCase = {
  id: UseCaseId;
  num: string;
  title: string;
  summary: string;
  href: string;
  docLabel: string;
  badgeTone: "blue" | "amber" | "red" | "green" | "teal" | "violet";
  badgeIcon: "brain" | "inbox" | "mic" | "pen" | "chat" | "alert" | "board" | "agents" | "water";
  notifyTitle: string;
  notifyBody: string;
  notifyAction: string;
  notifyRow: Row;
  openRow: Row;
  screenshot?: string;
  screenshotAlt?: string;
  step1Label?: string;
  step2Label?: string;
  notifySubtitle: string;
  openSubtitle: string;
  kind?: "screenshot" | "voice" | "reply" | "break";
};

const useCases: UseCase[] = [
  {
    id: "prep",
    num: "01",
    title: "Prep before every call",
    summary: "Opens plain, local Memory pages for the person and project you're about to meet.",
    href: "/docs/memory/",
    docLabel: "How Memory works",
    badgeTone: "blue",
    badgeIcon: "brain",
    notifyTitle: "Maya Chen call in 10 min",
    notifyBody: "2 facts and Lighthouse project notes are ready in Memory.",
    notifyAction: "Open Memory",
    notifyRow: rows.waving,
    openRow: rows.idle,
    screenshot: "/videos/memory.jpg",
    screenshotAlt: "ironpet Memory window showing Maya Chen's local facts and linked Lighthouse project",
    notifySubtitle: "Ghost pops a quiet heads-up before your call. Click Open Memory to see her notes.",
    openSubtitle: "ironpet opens straight to Maya Chen's local Memory page with sources and linked projects.",
  },
  {
    id: "meetings",
    num: "02",
    title: "Capture meetings into Inbox",
    summary: "Turns meeting follow-ups and watcher alerts into one clean local Inbox.",
    href: "/docs/meetings/",
    docLabel: "Meetings & Inbox",
    badgeTone: "green",
    badgeIcon: "inbox",
    notifyTitle: "Design Review summarized",
    notifyBody: "2 follow-ups added to your Inbox, including Q4 budget reply.",
    notifyAction: "Open Inbox",
    notifyRow: rows.jumping,
    openRow: rows.idle,
    screenshot: "/videos/inbox.jpg",
    screenshotAlt: "ironpet Inbox showing action items from a meeting and a watcher",
    notifySubtitle: "After your call finishes, Ghost notifies you that new action items are ready.",
    openSubtitle: "Clicking the bubble opens Inbox with meeting promises and watcher items grouped cleanly.",
  },
  {
    id: "voice",
    num: "03",
    title: "Talk hands-free in Voice mode",
    summary: "Press ⌃⇧V or say \"Hey Ghost\" to speak and hear replies out loud on local Mac models.",
    href: "/docs/voice/",
    docLabel: "Voice mode guide",
    badgeTone: "violet",
    badgeIcon: "mic",
    notifyTitle: "Listening · Hey Ghost",
    notifyBody: "\"What's blocking the Lighthouse release this week?\"",
    notifyAction: "Hear reply",
    notifyRow: rows.waving,
    openRow: rows.working,
    step1Label: "1. Voice wake",
    step2Label: "2. Ghost replies",
    notifySubtitle: "Press ⌃⇧V or say \"Hey Ghost\" to talk hands-free with on-device Parakeet speech recognition.",
    openSubtitle: "Ghost answers out loud with Kokoro voice while keeping the live transcript in Chat.",
    kind: "voice",
  },
  {
    id: "reply",
    num: "04",
    title: "Quick draft replies in any app",
    summary: "Press ⌃⌥R in Mail, Slack or any text box to draft in your own tone. Never auto-sends.",
    href: "/docs/using-ironpet/#fill-this-field",
    docLabel: "Fill this field",
    badgeTone: "amber",
    badgeIcon: "pen",
    notifyTitle: "Drafting in your voice",
    notifyBody: "Using Mail rules · Short & direct · No greeting.",
    notifyAction: "Insert draft",
    notifyRow: rows.working,
    openRow: rows.jumping,
    step1Label: "1. Press ⌃⌥R",
    step2Label: "2. Draft inserted",
    notifySubtitle: "Press ⌃⌥R in Mail, Slack or any field. A glowing border traces the box while Ghost writes.",
    openSubtitle: "The reply lands right inside the field in your voice and writing rules. ironpet never presses Send.",
    kind: "reply",
  },
  {
    id: "chat",
    num: "05",
    title: "Chat and approve edits inline",
    summary: "Ask Ghost in chat, inspect what it read, and approve edits before anything runs.",
    href: "/docs/chat/",
    docLabel: "Chat & approvals",
    badgeTone: "amber",
    badgeIcon: "chat",
    notifyTitle: "Found the flaky login test",
    notifyBody: "refreshToken() resolves late. Ready to fix login() if you say yes.",
    notifyAction: "Open Chat",
    notifyRow: rows.waiting,
    openRow: rows.working,
    screenshot: "/videos/chat.jpg",
    screenshotAlt: "ironpet Chat window with Ghost explaining the flaky login test and waiting for approval",
    notifySubtitle: "Ghost diagnoses the issue and taps you before changing a single line of code.",
    openSubtitle: "Clicking opens the Chat window where Ghost explains the root cause and asks before editing.",
  },
  {
    id: "alerts",
    num: "06",
    title: "Catch alerts and watchers quietly",
    summary: "Flags failed CI, PR reviews and scheduled watchers with one-click Ask Ghost.",
    href: "/docs/alerts/",
    docLabel: "Alerts & watchers",
    badgeTone: "red",
    badgeIcon: "alert",
    notifyTitle: "CI failed: you/web-app #42",
    notifyBody: "SettingsPage.test.tsx snapshot failed on main.",
    notifyAction: "Ask Ghost",
    notifyRow: rows.failed,
    openRow: rows.working,
    screenshot: "/videos/alerts.jpg",
    screenshotAlt: "ironpet Chat window investigating failed CI on you/web-app #42",
    notifySubtitle: "A background watcher spots a failed CI run and Ghost pops an alert beside your window.",
    openSubtitle: "One click on Ask Ghost opens Chat with the failing job log already diagnosed and a fix ready.",
  },
  {
    id: "dashboards",
    num: "07",
    title: "Build a mini dashboard in plain English",
    summary: "Ask for a custom sidebar board and ironpet builds a native view with saved local state.",
    href: "/docs/dashboards/",
    docLabel: "Dashboards",
    badgeTone: "blue",
    badgeIcon: "board",
    notifyTitle: "Work dashboard ready",
    notifyBody: "Pinned to your sidebar: 2 waiting, 3 working, 1 failed CI.",
    notifyAction: "Open Work",
    notifyRow: rows.jumping,
    openRow: rows.idle,
    screenshot: "/videos/dashboards.jpg",
    screenshotAlt: "ironpet Work sidebar dashboard showing waiting agents, failed CI and weekly bar chart",
    notifySubtitle: "Ask Ghost for a custom overview and it builds a native view right in your sidebar.",
    openSubtitle: "Clicking opens your live Work dashboard with counts, Needs you items and weekly activity.",
  },
  {
    id: "agents",
    num: "08",
    title: "Supervise coding agents",
    summary: "Watches Claude Code, Cursor and Codex live in one window, most urgent first.",
    href: "/docs/agents/",
    docLabel: "Coding agents guide",
    badgeTone: "amber",
    badgeIcon: "agents",
    notifyTitle: "4 coding agents active",
    notifyBody: "Cursor is editing web-app · Claude Code finished 2 tasks.",
    notifyAction: "Open Agents",
    notifyRow: rows.working,
    openRow: rows.working,
    screenshot: "/videos/agents.jpg",
    screenshotAlt: "ironpet Agents window showing live Cursor, Codex and Claude Code sessions",
    notifySubtitle: "Ghost tracks every coding agent running on your Mac and rolls up their status.",
    openSubtitle: "Clicking opens the Agents window listing working and finished sessions across all tools.",
  },
  {
    id: "breaks",
    num: "09",
    title: "Take breaks that respect your focus",
    summary: "Active-keyboard water and stretch reminders where Ghost drinks along with you.",
    href: "/docs/automations/",
    docLabel: "Break reminders",
    badgeTone: "teal",
    badgeIcon: "water",
    notifyTitle: "Drink some water",
    notifyBody: "Your agent is still working, good moment for a glass of water.",
    notifyAction: "Done",
    notifyRow: rows.drinking,
    openRow: rows.waving,
    step2Label: "2. Break logged",
    notifySubtitle: "After 45 min of active typing, Ghost drinks water with you. Click Done to log your break.",
    openSubtitle: "Break logged. Ghost waves and resets the active-typing timer without interrupting calls.",
    kind: "break",
  },
];

function BubbleBadge({ icon, tone }: { icon: UseCase["badgeIcon"]; tone: UseCase["badgeTone"] }) {
  return (
    <span className={`sc-bubble-badge is-${tone}`} aria-hidden="true">
      {icon === "brain" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <path d="M8 3.25a2.5 2.5 0 0 0-4.7 1.15A2.25 2.25 0 0 0 3.75 8.8 2.25 2.25 0 0 0 6 12.75h2m0-9.5a2.5 2.5 0 0 1 4.7 1.15 2.25 2.25 0 0 1-.45 4.4A2.25 2.25 0 0 1 10 12.75H8m0-9.5v9.5" />
        </svg>
      )}
      {icon === "inbox" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <path d="M2.25 8.75h3l1.25 2h3l1.25-2h3M3.5 3.25h9l1.25 5.5v4H2.25v-4l1.25-5.5Z" />
        </svg>
      )}
      {icon === "mic" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <rect x="6" y="2.25" width="4" height="6.5" rx="2" />
          <path d="M3.75 7.5a4.25 4.25 0 0 0 8.5 0M8 11.75v2" />
        </svg>
      )}
      {icon === "pen" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <path d="m10.75 2.75 2.5 2.5-7 7H3.75v-2.5l7-7Z" />
        </svg>
      )}
      {icon === "chat" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <path d="M3 4.25A1.75 1.75 0 0 1 4.75 2.5h6.5A1.75 1.75 0 0 1 13 4.25v5A1.75 1.75 0 0 1 11.25 11H6.5L3.5 13.5V11A1.75 1.75 0 0 1 3 9.25v-5Z" />
        </svg>
      )}
      {icon === "alert" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <path d="M8 2.25a4 4 0 0 0-4 4v2.5L2.75 10.5h10.5L12 8.75v-2.5a4 4 0 0 0-4-4Z" />
          <path d="M6.75 12.5a1.25 1.25 0 0 0 2.5 0" />
        </svg>
      )}
      {icon === "board" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <rect x="2.25" y="2.75" width="11.5" height="10.5" rx="2" />
          <path d="M5.5 10.5V7.5M8 10.5V5.75M10.5 10.5V8.5" />
        </svg>
      )}
      {icon === "agents" && (
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
          <rect x="2.25" y="3" width="11.5" height="10" rx="2" />
          <path d="M5 6.75 6.75 8 5 9.25M8.25 9.25h2.75" />
        </svg>
      )}
      {icon === "water" && (
        <svg viewBox="0 0 16 16" fill="currentColor">
          <path d="M8 2.1C8 2.1 3.75 7.05 3.75 10a4.25 4.25 0 1 0 8.5 0C12.25 7.05 8 2.1 8 2.1Z" />
        </svg>
      )}
    </span>
  );
}

function StagePet({
  row,
  size = "normal",
  reducedMotion,
}: {
  row: Row;
  size?: "normal" | "compact";
  reducedMotion: boolean;
}) {
  const [frame, setFrame] = useState(0);

  useEffect(() => {
    setFrame(0);
  }, [row]);

  useEffect(() => {
    if (reducedMotion) return;
    let idx = 0;
    let timer: ReturnType<typeof setTimeout>;
    const tick = () => {
      const dur = row.durations[idx] ?? 0.16;
      const isLast = idx + 1 >= row.durations.length;
      const ms = Math.max(100, Math.round((isLast && !row.loops ? 0.9 : dur) * 1000));
      timer = setTimeout(() => {
        idx = (idx + 1) % row.durations.length;
        setFrame(idx);
        tick();
      }, ms);
    };
    tick();
    return () => clearTimeout(timer);
  }, [row, reducedMotion]);

  const spriteScale = size === "compact" ? 0.36 : 0.56;
  const w = 192 * spriteScale;
  const h = 208 * spriteScale;
  const bgW = 1536 * spriteScale;
  const bgH = 2704 * spriteScale;
  const safeFrame = reducedMotion ? Math.floor(row.durations.length / 2) : frame % row.durations.length;

  return (
    <span
      className="sc-stage-sprite"
      aria-hidden="true"
      style={{
        width: `${w}px`,
        height: `${h}px`,
        backgroundImage: `url(${sheet.src})`,
        backgroundSize: `${bgW}px ${bgH}px`,
        backgroundPosition: `${-safeFrame * w}px ${-row.index * h}px`,
      }}
    />
  );
}

export function UseCaseShowcase() {
  const [activeId, setActiveId] = useState<UseCaseId>("prep");
  const [phase, setPhase] = useState<Phase>("notify");
  const [runId, setRunId] = useState(0);
  const [reducedMotion, setReducedMotion] = useState(false);

  const active = useCases.find((u) => u.id === activeId) ?? useCases[0];
  const kind = active.kind ?? "screenshot";

  useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    setReducedMotion(query.matches);
    const onChange = () => setReducedMotion(query.matches);
    query.addEventListener("change", onChange);
    return () => query.removeEventListener("change", onChange);
  }, []);

  // Auto-choreograph: show pet notification -> glide pointer onto button -> click -> open window/result
  useEffect(() => {
    if (reducedMotion) {
      setPhase(kind === "break" ? "notify" : "open");
      return;
    }

    setPhase("notify");
    const tGlide = setTimeout(() => setPhase("gliding"), 1150);
    const tClick = setTimeout(() => setPhase("clicking"), 1850);
    const tOpen = setTimeout(() => setPhase("open"), 2250);

    return () => {
      clearTimeout(tGlide);
      clearTimeout(tClick);
      clearTimeout(tOpen);
    };
  }, [active.id, kind, runId, reducedMotion]);

  function selectCase(id: UseCaseId) {
    setActiveId(id);
    setRunId((r) => r + 1);
  }

  function replay() {
    setRunId((r) => r + 1);
  }

  function openNow() {
    setPhase("open");
  }

  function showNotification() {
    setPhase("notify");
  }

  const isOpen = phase === "open";
  const subtitle = isOpen ? active.openSubtitle : active.notifySubtitle;
  const menubarApp = kind === "reply" ? "Mail" : "ironpet";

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
                  onClick={() => {
                    trackEvent("demo_interact", { demo: "use_cases", item: item.id });
                    selectCase(item.id);
                  }}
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
              <button
                type="button"
                className="showcase-replay-btn"
                onClick={replay}
                aria-label="Replay notification to window animation"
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
              <Link className="text-link" href={active.href}>
                {active.docLabel}
              </Link>
            </div>
          </div>

          {/* 60fps interactive macOS desktop stage */}
          <div className={`sc-desktop is-${phase} is-kind-${kind}`}>
            {/* Serene misty-sage hills wallpaper */}
            <svg
              className="sc-desktop-wallpaper"
              viewBox="0 0 800 560"
              preserveAspectRatio="xMidYMid slice"
              aria-hidden="true"
            >
              <defs>
                <linearGradient id="sc-sky" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stopColor="#d3e3dc" />
                  <stop offset="65%" stopColor="#e4ebe5" />
                  <stop offset="100%" stopColor="#cbdcd4" />
                </linearGradient>
                <radialGradient id="sc-sun" cx="50%" cy="50%" r="50%">
                  <stop offset="0%" stopColor="#fff8e0" stopOpacity="0.9" />
                  <stop offset="100%" stopColor="#fff8e0" stopOpacity="0" />
                </radialGradient>
              </defs>
              <rect width="800" height="560" fill="url(#sc-sky)" />
              <circle cx="655" cy="96" r="88" fill="url(#sc-sun)" />
              <path d="M0 370 Q210 315 430 365 T800 345 L800 560 L0 560 Z" fill="#a8c1b9" />
              <path d="M0 430 Q260 390 520 442 T800 415 L800 560 L0 560 Z" fill="#7f9f98" />
              <path d="M0 492 Q240 462 490 502 T800 480 L800 560 L0 560 Z" fill="#5e7d78" />
            </svg>

            {/* Real macOS menu bar */}
            <div className="sc-menubar" aria-hidden="true">
              <div className="sc-menubar-left">
                <strong>{menubarApp}</strong>
                <span>File</span>
                <span>Edit</span>
                <span>View</span>
                <span>Window</span>
              </div>
              <div className="sc-menubar-right">
                <img src="/icon.png" alt="" width={13} height={13} />
                <span>Tue 10:50</span>
              </div>
            </div>

            {/* Real ironpet Mac window (for screenshot cases) */}
            {kind === "screenshot" && active.screenshot && (
              <div className={`sc-app-window${isOpen ? " is-visible" : ""}`}>
                <img
                  src={active.screenshot}
                  alt={active.screenshotAlt ?? active.title}
                  className="sc-app-window-img"
                />
              </div>
            )}

            {/* Voice mode interactive Mac window */}
            {kind === "voice" && (
              <div className={`sc-custom-window sc-voice-window${isOpen ? " is-visible" : ""}`}>
                <div className="sc-win-bar">
                  <span className="sc-win-lights" aria-hidden="true">
                    <i />
                    <i />
                    <i />
                  </span>
                  <span className="sc-win-title">ironpet · Voice mode</span>
                  <span className="sc-win-chip">On-device · Kokoro</span>
                </div>
                <div className="sc-voice-body">
                  <div className="sc-voice-user">
                    <span>You spoke</span>
                    <p>&ldquo;What&apos;s blocking the Lighthouse release this week?&rdquo;</p>
                  </div>
                  <div className="sc-voice-reply">
                    <div className="sc-voice-reply-head">
                      <img src="/icon.png" alt="" width={20} height={20} />
                      <strong>Ghost is speaking</strong>
                      <span className="sc-wave" aria-hidden="true">
                        <i />
                        <i />
                        <i />
                        <i />
                        <i />
                      </span>
                    </div>
                    <p>
                      Maya is waiting on the revised Q3 timeline before Friday, and PR #412 has one failing snapshot
                      test. Want me to fix the test first?
                    </p>
                  </div>
                  <div className="sc-voice-foot">
                    <span>Parakeet STT · Kokoro TTS · Zero cloud audio</span>
                    <span className="sc-voice-kbd">⌃⇧V to stop</span>
                  </div>
                </div>
              </div>
            )}

            {/* Quick draft reply (Fill this field ⌃⌥R) in Mail */}
            {kind === "reply" && (
              <div className="sc-custom-window sc-mail-window is-visible">
                <div className="sc-win-bar">
                  <span className="sc-win-lights" aria-hidden="true">
                    <i />
                    <i />
                    <i />
                  </span>
                  <span className="sc-win-title">Mail · Sam Rivera · Q4 budget</span>
                  <span className="sc-win-chip">⌃⌥R Fill this field</span>
                </div>
                <div className="sc-mail-body">
                  <div className="sc-mail-incoming">
                    <span>Sam Rivera · 9:18 AM</span>
                    <p>Does Friday afternoon work to lock the Q4 budget numbers before finance closes?</p>
                  </div>
                  <div className={`sc-mail-composer${!isOpen ? " is-tracing" : " is-filled"}`}>
                    {!isOpen ? (
                      <span className="sc-mail-working">
                        <span className="sc-mail-spinner" aria-hidden="true" />
                        <span>Writing reply in your Mail style…</span>
                      </span>
                    ) : (
                      <span className="sc-mail-draft">
                        Friday afternoon works well. I&apos;ll send the updated Q3 timeline ahead of the call.
                      </span>
                    )}
                  </div>
                  <div className="sc-mail-foot">
                    <span className="sc-mail-rule">
                      {isOpen ? "Draft inserted · Never presses Send" : "Rule: Short & direct · No greeting"}
                    </span>
                    <span className={`sc-mail-send${isOpen ? " is-ready" : ""}`}>Send</span>
                  </div>
                </div>
              </div>
            )}

            {/* Break logged confirmation card (for step 09 after clicking Done) */}
            {kind === "break" && (
              <div className={`sc-break-logged${isOpen ? " is-visible" : ""}`}>
                <span className="sc-break-check" aria-hidden="true">
                  ✓
                </span>
                <div>
                  <strong>Break logged</strong>
                  <span>Next water reminder after 45 min of active typing.</span>
                </div>
                <button type="button" className="sc-bubble-btn" onClick={showNotification}>
                  Show again
                </button>
              </div>
            )}

            {/* Ghost + macOS speech-bubble notification */}
            <div className={`sc-pet-cluster${isOpen && kind !== "break" ? " is-docked" : ""}`}>
              {(!isOpen || kind === "break") && (
                <div
                  className={`sc-pet-bubble${phase === "clicking" ? " is-pressed" : ""}${
                    kind === "break" && isOpen ? " is-hidden" : ""
                  }`}
                  role="button"
                  tabIndex={0}
                  onClick={openNow}
                  onKeyDown={(e) => {
                    if (e.key === "Enter" || e.key === " ") {
                      e.preventDefault();
                      openNow();
                    }
                  }}
                >
                  <BubbleBadge icon={active.badgeIcon} tone={active.badgeTone} />
                  <div className="sc-bubble-body">
                    <div className="sc-bubble-title-row">
                      <strong>{active.notifyTitle}</strong>
                      {kind === "voice" && (
                        <span className="sc-wave is-small" aria-hidden="true">
                          <i />
                          <i />
                          <i />
                          <i />
                        </span>
                      )}
                    </div>
                    <p>{active.notifyBody}</p>
                    <div className="sc-bubble-actions">
                      <span className={`sc-bubble-btn is-primary${phase === "clicking" ? " is-clicked" : ""}`}>
                        {active.notifyAction}
                        {!reducedMotion && (
                          <svg
                            key={`ptr-${active.id}-${runId}`}
                            className={`sc-pointer is-${phase}`}
                            viewBox="0 0 24 24"
                            aria-hidden="true"
                          >
                            <path
                              d="M5 2.5v17l4.4-4.1 2.9 6.3 2.7-1.2-2.9-6.2 6-.3z"
                              fill="#141820"
                              stroke="#ffffff"
                              strokeWidth="1.7"
                              strokeLinejoin="round"
                            />
                          </svg>
                        )}
                      </span>
                      {kind === "break" && <span className="sc-bubble-btn">Snooze 10 min</span>}
                    </div>
                  </div>
                </div>
              )}

              <button
                type="button"
                className="sc-pet-trigger"
                onClick={isOpen ? showNotification : openNow}
                aria-label={isOpen ? "Show Ghost notification again" : `Click Ghost to ${active.notifyAction}`}
                title={isOpen ? "Click Ghost to see notification again" : active.notifyAction}
              >
                <StagePet
                  row={isOpen ? active.openRow : active.notifyRow}
                  size={isOpen && kind !== "break" ? "compact" : "normal"}
                  reducedMotion={reducedMotion}
                />
              </button>
            </div>
          </div>

          {/* Crisp subtitle bar explaining exactly what is happening right now */}
          <div className="sc-subtitle-bar">
            <div className="sc-step-pills" role="tablist" aria-label="Preview steps">
              <button
                type="button"
                role="tab"
                aria-selected={!isOpen}
                className={`sc-step-pill${!isOpen ? " is-active" : ""}`}
                onClick={showNotification}
              >
                <span className="sc-step-dot" aria-hidden="true" />
                <span>{active.step1Label ?? "1. Pet notifies"}</span>
              </button>
              <button
                type="button"
                role="tab"
                aria-selected={isOpen}
                className={`sc-step-pill${isOpen ? " is-active" : ""}`}
                onClick={openNow}
              >
                <span className="sc-step-dot" aria-hidden="true" />
                <span>{active.step2Label ?? "2. Window opens"}</span>
              </button>
            </div>
            <p key={`${active.id}-${isOpen ? "open" : "notify"}`} className="sc-subtitle-text">
              {subtitle}
            </p>
          </div>
        </div>
      </div>
    </div>
  );
}
