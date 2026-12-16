"use client";

import { useEffect, useRef, useState, type PointerEvent } from "react";
import { cellPosition, lookIndex, lookRow, rows, type Row } from "@/components/ghost/atlas";

type StateId = "idle" | "working" | "waiting" | "done" | "alert" | "break";

type CompanionState = {
  id: StateId;
  label: string;
  description: string;
  row: Row;
  windowTitle: string;
  statusPill: string;
  statusTone: "neutral" | "blue" | "amber" | "green" | "red" | "teal";
  bubbleTitle: string;
  bubbleBody: string;
};

const states: CompanionState[] = [
  {
    id: "idle",
    label: "Idle",
    description: "Sits quietly beside your windows; eyes follow your cursor.",
    row: rows.idle,
    windowTitle: "Today · All quiet",
    statusPill: "Standing by",
    statusTone: "neutral",
    bubbleTitle: "Quietly on standby",
    bubbleBody: "Move your cursor over the stage. Ghost watches where you point.",
  },
  {
    id: "working",
    label: "Working",
    description: "Reading a meeting, checking a watcher, or tracking an agent.",
    row: rows.working,
    windowTitle: "Design Review · Summarizing",
    statusPill: "Working",
    statusTone: "blue",
    bubbleTitle: "Reading Design Review",
    bubbleBody: "Pulling your action items into Inbox and updating Maya's Memory page…",
  },
  {
    id: "waiting",
    label: "Waiting for you",
    description: "Pauses with Allow / Deny right beside your pet.",
    row: rows.waiting,
    windowTitle: "Claude Code · Waiting for approval",
    statusPill: "Needs you",
    statusTone: "amber",
    bubbleTitle: "Claude Code wants to run",
    bubbleBody: "npm test -- --watch=false",
  },
  {
    id: "done",
    label: "Done",
    description: "Jumps to let you know a task or agent finished.",
    row: rows.jumping,
    windowTitle: "Claude Code · Finished",
    statusPill: "Done",
    statusTone: "green",
    bubbleTitle: "All 24 tests passed",
    bubbleBody: "Edited 3 files · Ready for your review.",
  },
  {
    id: "alert",
    label: "Alert",
    description: "Flags a failed CI run or changed watcher right away.",
    row: rows.failed,
    windowTitle: "GitHub Watcher · CI failed",
    statusPill: "Alert",
    statusTone: "red",
    bubbleTitle: "CI failed on main (#142)",
    bubbleBody: "Click Ask to open a chat with the failing log already attached.",
  },
  {
    id: "break",
    label: "Break time",
    description: "Counts only active keyboard time; drinks water with you.",
    row: rows.drinking,
    windowTitle: "Wellbeing · 45m active typing",
    statusPill: "Water break",
    statusTone: "teal",
    bubbleTitle: "Time for a glass of water",
    bubbleBody: "Only active keyboard minutes count, so it never interrupts a call.",
  },
];

export function CompanionStates() {
  const [selectedId, setSelectedId] = useState<StateId>("idle");
  const [waitingDecision, setWaitingDecision] = useState<"pending" | "allowed" | "denied">("pending");
  const [frame, setFrame] = useState(0);
  const [look, setLook] = useState<number | null>(null);
  const [reducedMotion, setReducedMotion] = useState(false);

  const spriteRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    setReducedMotion(query.matches);
    const onChange = () => setReducedMotion(query.matches);
    query.addEventListener("change", onChange);
    return () => query.removeEventListener("change", onChange);
  }, []);

  const selected = states.find((s) => s.id === selectedId) ?? states[0];

  const activeRow: Row =
    selected.id === "waiting"
      ? waitingDecision === "allowed"
        ? rows.jumping
        : waitingDecision === "denied"
          ? rows.idle
          : rows.waiting
      : selected.row;

  useEffect(() => {
    setFrame(0);
  }, [activeRow]);

  useEffect(() => {
    if (reducedMotion) return;
    let timer: ReturnType<typeof setTimeout>;
    const dur = activeRow.durations[frame] ?? 0.2;
    const isLast = frame + 1 >= activeRow.durations.length;

    if (isLast && !activeRow.loops) {
      // Gentle pause before replaying one-shot animations (jumping, drinking) so the state stays alive.
      timer = setTimeout(() => setFrame(0), 1150);
    } else {
      timer = setTimeout(() => {
        setFrame(isLast ? 0 : frame + 1);
      }, dur * 1000);
    }

    return () => clearTimeout(timer);
  }, [activeRow, frame, reducedMotion]);

  function selectState(id: StateId) {
    setSelectedId(id);
    setLook(null);
    if (id === "waiting") {
      setWaitingDecision("pending");
    }
  }

  function handleStagePointerMove(e: PointerEvent<HTMLDivElement>) {
    if (selectedId !== "idle" || reducedMotion) return;
    const el = spriteRef.current;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const dx = e.clientX - (rect.left + rect.width / 2);
    const dy = e.clientY - (rect.top + rect.height * 0.38);
    if (Math.hypot(dx, dy) < 38) {
      setLook(null);
    } else {
      setLook(lookIndex(dx, dy));
    }
  }

  const showLook = selectedId === "idle" && look !== null && !reducedMotion;
  const safeFrame = Math.min(frame, activeRow.durations.length - 1);
  const displayFrame = reducedMotion && !activeRow.loops ? Math.floor(activeRow.durations.length / 2) : safeFrame;
  const spritePosition = showLook
    ? cellPosition(lookRow + Math.floor(look / 8), look % 8)
    : cellPosition(activeRow.index, displayFrame);

  return (
    <div className="companion-explorer">
      <div
        className="companion-stage"
        onPointerMove={handleStagePointerMove}
        onPointerLeave={() => setLook(null)}
      >
        <div className="companion-menubar" aria-hidden="true">
          <span className="companion-menubar-app">ironpet</span>
          <span>Today</span>
          <span>Memory</span>
          <span>Inbox</span>
          <span className={`companion-status-pill is-${selected.statusTone}`}>{selected.statusPill}</span>
        </div>

        <div className="companion-workspace">
          <div className="companion-window" aria-hidden="true">
            <div className="companion-win-bar">
              <span className="how-lights">
                <i />
                <i />
                <i />
              </span>
              <span>{selected.windowTitle}</span>
            </div>
            <div className="companion-win-lines">
              <span className="is-w70" />
              <span className="is-w92" />
              <span className="is-w55" />
            </div>
          </div>

          <div className="companion-pet-area" aria-live="polite">
            <div className="companion-bubble">
              {selected.id === "waiting" ? (
                waitingDecision === "pending" ? (
                  <>
                    <p className="companion-bubble-title">{selected.bubbleTitle}</p>
                    <code className="companion-bubble-code">{selected.bubbleBody}</code>
                    <div className="companion-bubble-actions">
                      <button
                        type="button"
                        onClick={() => setWaitingDecision("denied")}
                      >
                        Deny <kbd>Esc</kbd>
                      </button>
                      <button
                        type="button"
                        className="is-primary"
                        onClick={() => setWaitingDecision("allowed")}
                      >
                        Allow <kbd>⌘↩</kbd>
                      </button>
                    </div>
                  </>
                ) : waitingDecision === "allowed" ? (
                  <>
                    <p className="companion-bubble-title">Allowed · tests passed</p>
                    <p className="companion-bubble-body">
                      Ghost ran the command after you approved and jumped when it finished.
                    </p>
                    <div className="companion-bubble-actions">
                      <button type="button" onClick={() => setWaitingDecision("pending")}>
                        Try again
                      </button>
                    </div>
                  </>
                ) : (
                  <>
                    <p className="companion-bubble-title">Denied · nothing ran</p>
                    <p className="companion-bubble-body">
                      The command was blocked and the agent was told no.
                    </p>
                    <div className="companion-bubble-actions">
                      <button type="button" onClick={() => setWaitingDecision("pending")}>
                        Try again
                      </button>
                    </div>
                  </>
                )
              ) : (
                <>
                  <p className="companion-bubble-title">{selected.bubbleTitle}</p>
                  <p className="companion-bubble-body">{selected.bubbleBody}</p>
                </>
              )}
            </div>

            <div
              ref={spriteRef}
              className="companion-sprite-wrap"
              role="img"
              aria-label={`Ghost animation in ${selected.label} state`}
            >
              <span className="sprite" style={{ backgroundPosition: spritePosition }} />
            </div>
          </div>
        </div>
      </div>

      <div className="companion-list" role="group" aria-label="Choose a Ghost state">
        {states.map((state) => {
          const isActive = state.id === selected.id;
          return (
            <button
              key={state.id}
              type="button"
              className={`companion-item${isActive ? " is-active" : ""}`}
              aria-pressed={isActive}
              onClick={() => selectState(state.id)}
            >
              <span className={`companion-item-dot is-${state.statusTone}`} aria-hidden="true" />
              <span className="companion-item-text">
                <strong>{state.label}</strong>
                <span>{state.description}</span>
              </span>
            </button>
          );
        })}
      </div>
    </div>
  );
}
