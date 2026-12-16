"use client";

import Link from "next/link";
import { useEffect, useRef, useState } from "react";

type UseCaseId = "prep" | "meetings" | "chat" | "alerts" | "dashboards" | "agents" | "breaks";

type UseCase = {
  id: UseCaseId;
  num: string;
  title: string;
  summary: string;
  href: string;
  docLabel: string;
  video: string;
  poster: string;
  width: number;
  height: number;
  fit?: "cover" | "contain";
  ariaLabel: string;
};

const useCases: UseCase[] = [
  {
    id: "prep",
    num: "01",
    title: "Prep before every call",
    summary: "Opens plain, local Memory pages for the person and project you're about to meet.",
    href: "/docs/memory/",
    docLabel: "How Memory works",
    video: "/videos/memory.mp4",
    poster: "/videos/memory.jpg",
    width: 1752,
    height: 1312,
    ariaLabel: "ironpet Memory window showing Maya Chen's facts and linked Lighthouse project",
  },
  {
    id: "meetings",
    num: "02",
    title: "Capture meetings into Inbox",
    summary: "Turns meeting follow-ups and watcher alerts into one clean local Inbox.",
    href: "/docs/meetings/",
    docLabel: "Meetings & Inbox",
    video: "/videos/inbox.mp4",
    poster: "/videos/inbox.jpg",
    width: 1752,
    height: 1312,
    ariaLabel: "ironpet Inbox showing action items from a meeting and a watcher",
  },
  {
    id: "chat",
    num: "03",
    title: "Chat and approve edits inline",
    summary: "Ask Ghost in chat, inspect what it read, and approve edits before anything runs.",
    href: "/docs/chat/",
    docLabel: "Chat & approvals",
    video: "/videos/chat.mp4",
    poster: "/videos/chat.jpg",
    width: 1752,
    height: 1312,
    ariaLabel: "ironpet Chat window with Ghost diagnosing a flaky login test and editing after approval",
  },
  {
    id: "alerts",
    num: "04",
    title: "Catch alerts and watchers quietly",
    summary: "Flags failed CI, PR reviews and scheduled watchers with one-click Ask Ghost.",
    href: "/docs/alerts/",
    docLabel: "Alerts & watchers",
    video: "/videos/alerts.mp4",
    poster: "/videos/alerts.jpg",
    width: 1752,
    height: 1312,
    ariaLabel: "ironpet Alerts and Ask Ghost investigating a failed CI build",
  },
  {
    id: "dashboards",
    num: "05",
    title: "Build a mini dashboard in plain English",
    summary: "Ask for a custom sidebar board and ironpet builds a native view with saved local state.",
    href: "/docs/dashboards/",
    docLabel: "Dashboards",
    video: "/videos/dashboards.mp4",
    poster: "/videos/dashboards.jpg",
    width: 1752,
    height: 1312,
    ariaLabel: "ironpet native Work dashboard in the sidebar showing active agents, failed CI and weekly chart",
  },
  {
    id: "agents",
    num: "06",
    title: "Supervise coding agents",
    summary: "Watches Claude Code, Cursor and Codex live in one window, most urgent first.",
    href: "/docs/agents/",
    docLabel: "Coding agents guide",
    video: "/videos/agents.mp4",
    poster: "/videos/agents.jpg",
    width: 1752,
    height: 1312,
    ariaLabel: "ironpet Agents window tracking Cursor, Codex and Claude Code sessions",
  },
  {
    id: "breaks",
    num: "07",
    title: "Take breaks that respect your focus",
    summary: "Active-keyboard water and stretch reminders where Ghost drinks along with you.",
    href: "/docs/automations/",
    docLabel: "Break reminders",
    video: "/videos/pet.mp4",
    poster: "/videos/pet.jpg",
    width: 1054,
    height: 746,
    fit: "contain",
    ariaLabel: "Ghost drinking water beside a Drink some water reminder bubble with Done and Snooze buttons",
  },
];

export function UseCaseShowcase() {
  const [activeId, setActiveId] = useState<UseCaseId>("prep");
  const [reducedMotion, setReducedMotion] = useState(false);
  const videoRef = useRef<HTMLVideoElement>(null);

  const active = useCases.find((u) => u.id === activeId) ?? useCases[0];

  useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    setReducedMotion(query.matches);
    const onChange = () => setReducedMotion(query.matches);
    query.addEventListener("change", onChange);
    return () => query.removeEventListener("change", onChange);
  }, []);

  useEffect(() => {
    const el = videoRef.current;
    if (!el) return;
    el.currentTime = 0;
    if (reducedMotion) {
      el.pause();
      return;
    }
    el.muted = true;
    el.play().catch(() => {
      // Autoplay blocked by browser settings; poster remains visible.
    });
  }, [active.id, reducedMotion]);

  function replay() {
    const el = videoRef.current;
    if (!el) return;
    el.currentTime = 0;
    el.muted = true;
    el.play().catch(() => {});
  }

  function togglePlay() {
    const el = videoRef.current;
    if (!el) return;
    if (el.paused) {
      el.play().catch(() => {});
    } else {
      el.pause();
    }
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
                  onClick={() => setActiveId(item.id)}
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
                aria-label="Replay preview video"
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

          <div className={`showcase-media-frame${active.fit === "contain" ? " is-contain" : ""}`}>
            <video
              key={active.id}
              ref={videoRef}
              className="showcase-media-video"
              autoPlay={!reducedMotion}
              muted
              loop
              playsInline
              preload="auto"
              poster={active.poster}
              width={active.width}
              height={active.height}
              onClick={togglePlay}
              aria-label={active.ariaLabel}
            >
              <source src={active.video} type="video/mp4" />
            </video>
          </div>
        </div>
      </div>
    </div>
  );
}
