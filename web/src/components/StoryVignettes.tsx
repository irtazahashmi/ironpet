"use client";

import Link from "next/link";
import { useEffect, useRef, type ReactNode } from "react";

function StoryPanel({
  tone,
  screenClass,
  children,
}: {
  tone: "warm" | "blush" | "ice";
  screenClass: string;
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

    if (reduced) {
      el.dataset.story = "done";
      const end = ticks.length ? ticks[ticks.length - 1] + 1 : 9999;
      applyAt(end);
      return;
    }

    const clearTimers = () => {
      for (const id of timersRef.current) clearTimeout(id);
      timersRef.current = [];
    };

    const reset = () => {
      clearTimers();
      el.dataset.story = "ready";
      applyAt(-1);
    };

    const play = () => {
      if (el.dataset.story === "play") return;
      clearTimers();
      el.dataset.story = "play";
      timersRef.current = ticks.map((ms) => setTimeout(() => applyAt(ms), ms));
    };

    reset();

    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.intersectionRatio >= 0.45) {
            play();
          } else if (!entry.isIntersecting) {
            reset();
          }
        }
      },
      { threshold: [0, 0.45] },
    );

    observer.observe(el);
    return () => {
      clearTimers();
      observer.disconnect();
    };
  }, []);

  function replay() {
    const el = screenRef.current;
    if (!el) return;
    for (const id of timersRef.current) clearTimeout(id);
    timersRef.current = [];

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

    el.dataset.story = "ready";
    applyAt(-1);
    requestAnimationFrame(() => {
      requestAnimationFrame(() => {
        el.dataset.story = "play";
        timersRef.current = ticks.map((ms) => setTimeout(() => applyAt(ms), ms));
      });
    });
  }

  return (
    <div className={`story-stage is-${tone}`}>
      <div className="story-panel">
        <div ref={screenRef} className={`pet-screen ${screenClass}`}>
          {children}
        </div>
      </div>
      <button type="button" className="story-replay" onClick={replay} aria-label="Replay animation">
        <svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" strokeWidth="1.7" aria-hidden="true">
          <path d="M13.5 8a5.5 5.5 0 1 1-1.45-3.73" strokeLinecap="round" />
          <path d="M13.5 2.5v2.75H10.75" strokeLinecap="round" strokeLinejoin="round" />
        </svg>
        <span>Replay</span>
      </button>
    </div>
  );
}

export function StoryVignettes() {
  return (
    <div className="story-stack">
      {/* Scene 1: Before the call — Ghost opens Maya Chen's Memory page */}
      <article className="story-row">
        <div className="story-copy">
          <span className="story-step">10:50 AM · Before your call</span>
          <h3>Walk into every call prepared.</h3>
          <p className="story-lede">
            Before a call, ask Ghost who you&apos;re meeting. It pulls together everything it learned about them and
            their projects from past chats, meetings and screen reviews—so you walk in prepared without digging through
            tabs.
          </p>
          <p className="story-note">
            Every page is plain, editable, and stored locally on your Mac. Nothing is uploaded to an ironpet server.
          </p>
          <div className="feature-links">
            <Link className="text-link" href="/docs/memory/">
              How Memory works
            </Link>
          </div>
        </div>

        <StoryPanel tone="warm" screenClass="pet-brief-screen">
          <div className="pet-chat">
            <div className="pet-msg" data-at="0">
              <div className="pet-bubble">
                <div className="pet-text">
                  <p>Your call with Maya Chen starts in 10 min. Here&apos;s her Memory page:</p>
                </div>
                <div className="pet-attachment" data-at="1150" data-until="1800">
                  <svg width="22" height="22" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                    <path d="M14.75 15.25H1.25V.75h13.5zm-12-1.5h10.5V2.25H2.75zm8-3.25h-5.5V9h5.5zm0-3.5h-5.5V5.5h5.5z" />
                  </svg>
                  <svg className="pet-cursor" data-at="400" viewBox="0 0 24 24" aria-hidden="true">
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

          <article className="pet-brief" data-at="1400">
            <div className="pet-brief-kicker">Memory · Person</div>
            <div className="pet-brief-title">Maya Chen</div>
            <div className="pet-brief-meta">Linked project: Lighthouse · Editable locally on Mac</div>
            <div className="pet-brief-heading">Open from Design Review</div>
            <div className="pet-brief-box">
              <p>
                Maya is waiting on the revised Q3 timeline before Friday, captured from Tuesday&apos;s meeting summary.
              </p>
            </div>
            <div className="pet-brief-heading">Learned from chat &amp; screen</div>
            <ul>
              <li>Owns the Lighthouse repository and reviews every release build.</li>
              <li>Prefers short weekly check-ins over long status docs.</li>
              <li>Asked that whoever picks up a Lighthouse issue assigns it to themselves.</li>
            </ul>
            <div className="pet-brief-heading">Ask on the call</div>
            <ul>
              <li>Confirm Friday delivery for the revised timeline?</li>
              <li>Who is signing off on the next release build?</li>
            </ul>
          </article>
        </StoryPanel>
      </article>

      {/* Scene 2: After the call — Meeting summary -> Inbox items + reminder approval */}
      <article className="story-row is-flipped">
        <div className="story-copy">
          <span className="story-step">11:32 AM · Right after the call</span>
          <h3>Never drop what you promised.</h3>
          <p className="story-lede">
            Record a Zoom, Teams, Slack or in-the-room call on your Mac or iPhone. Ghost transcribes it with local
            speaker recognition, writes <code>summary.md</code>, drops your own action items straight into Inbox, and
            asks before scheduling reminders.
          </p>
          <p className="story-note">
            Meeting recording and speaker recognition stay off until you turn them on, and nothing records or runs
            without you.
          </p>
          <div className="feature-links">
            <Link className="text-link" href="/docs/meetings/">
              Meetings
            </Link>
            <Link className="text-link" href="/docs/inbox/">
              Inbox
            </Link>
          </div>
        </div>

        <StoryPanel tone="blush" screenClass="pet-reply-screen">
          <div className="pet-chat">
            <div className="pet-msg">
              <div className="pet-bubble" data-at="0">
                <div className="pet-text">
                  <p>
                    Meeting summary ready for Design Review (28 min). You promised to{" "}
                    <mark className="pet-mark" data-at="600" data-until="2600">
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

            <div className="pet-msg is-you" data-at="1500">
              <div className="pet-bubble">
                <div className="pet-text">
                  <p>Yes, add the reminder</p>
                </div>
              </div>
            </div>

            <div className="pet-msg pet-msg-slot">
              <div className="pet-working" data-at="2000" data-until="2600" aria-hidden="true">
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
              <div className="pet-bubble" data-at="2600">
                <div className="pet-text">
                  <p>
                    Reminder set for Thu 14:00{" "}
                    <span className="pet-emoji" data-at="2750">
                      ✅
                    </span>
                  </p>
                </div>
              </div>
            </div>
          </div>
        </StoryPanel>
      </article>

      {/* Scene 3: While you focus — Local automation watcher + Ghost bubble */}
      <article className="story-row">
        <div className="story-copy">
          <span className="story-step">2:15 PM · While you focus</span>
          <h3>Handles the checks and breaks you forget.</h3>
          <p className="story-lede">
            Describe a watcher, scheduled brief or break reminder once in plain English, and Ghost adds it to your local
            automations. It checks URLs, commands, mail or GitHub quietly in the background and speaks up only when
            something changes.
          </p>
          <p className="story-note">
            Morning briefs and Welcome back run from data already on your Mac with zero extra AI calls. Break reminders
            count only active keyboard time.
          </p>
          <div className="feature-links">
            <Link className="text-link" href="/docs/automations/">
              Automations
            </Link>
            <Link className="text-link" href="/docs/dashboards/">
              Dashboards
            </Link>
          </div>
        </div>

        <StoryPanel tone="ice" screenClass="pet-watch-screen">
          <div
            className="pet-mac-note"
            data-at="550"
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
        </StoryPanel>
      </article>
    </div>
  );
}
