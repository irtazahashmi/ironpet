type StatusTone = "yes" | "partial" | "no" | "paid";

type CompareCell = {
  tone: StatusTone;
  headline: string;
  detail: string;
};

type CompareRow = {
  aspect: string;
  ironpet: CompareCell;
  skydive: CompareCell;
  codexPet: CompareCell;
};

const pillars = [
  {
    tone: "free" as const,
    tag: "$0 forever",
    title: "Free & MIT open source",
    body: "No $100 to $500/mo plan and no per-minute credit meter. Connect the AI CLI or API key you already have.",
  },
  {
    tone: "local" as const,
    tag: "~/.ironpet",
    title: "100% on your own Mac",
    body: "Memory, meeting notes, and Inbox stay in plain SQLite and Markdown on your disk. Zero ironpet cloud servers.",
  },
  {
    tone: "open" as const,
    tag: "Any model",
    title: "Every agent, plus your pets",
    body: "Works with Claude Code, Cursor, Codex, Gemini CLI, Copilot, Pi, OpenCode, OpenRouter, and Codex pet sprites.",
  },
];

const rows: CompareRow[] = [
  {
    aspect: "Price",
    ironpet: {
      tone: "yes",
      headline: "$0 forever (MIT)",
      detail: "Uses the AI CLI or model account you already pay for. No extra subscription or credit meter.",
    },
    skydive: {
      tone: "paid",
      headline: "$100 to $500/mo",
      detail: "Requires ChatGPT Pro or Business Premium. Extra usage bills per second in credits.",
    },
    codexPet: {
      tone: "partial",
      headline: "Tied to Codex plan",
      detail: "Ships inside OpenAI's Codex app; standalone pet apps are status renderers only.",
    },
  },
  {
    aspect: "Where your data lives",
    ironpet: {
      tone: "yes",
      headline: "100% local on your Mac",
      detail: "Stored in ~/.ironpet (SQLite + Markdown). Zero ironpet servers, zero accounts.",
    },
    skydive: {
      tone: "no",
      headline: "OpenAI cloud",
      detail: "Streams live screen video and mic audio to OpenAI; transcripts and summaries may be retained.",
    },
    codexPet: {
      tone: "partial",
      headline: "Session status only",
      detail: "Reflects Codex activity, with no local Memory vault, meeting archive, or Inbox.",
    },
  },
  {
    aspect: "Models & coding agents",
    ironpet: {
      tone: "yes",
      headline: "Any model or agent",
      detail: "Claude Code, Cursor, Codex, Gemini CLI, Copilot, Pi, OpenCode, and OpenRouter.",
    },
    skydive: {
      tone: "no",
      headline: "OpenAI only",
      detail: "Locked to ChatGPT and GPT-6 models inside the ChatGPT Mac app.",
    },
    codexPet: {
      tone: "no",
      headline: "Codex only",
      detail: "Built around Codex sessions rather than multi-provider chat or desktop workflows.",
    },
  },
  {
    aspect: "What it can do",
    ironpet: {
      tone: "yes",
      headline: "Full daily companion",
      detail: "Screen help, voice mode, quick replies in any app, local meetings, Memory, Inbox, watchers, and dashboards.",
    },
    skydive: {
      tone: "partial",
      headline: "Live cursor & voice control",
      detail: "Clicks and types across apps in real time, metered by weekly hours. No local Memory or meeting notes.",
    },
    codexPet: {
      tone: "no",
      headline: "Desktop status pet",
      detail: "Walks, naps, and waves when Codex needs attention. No voice, screen help, replies, or meetings.",
    },
  },
  {
    aspect: "Safety & approvals",
    ironpet: {
      tone: "yes",
      headline: "Allow / Deny before action",
      detail: "One-click approval beside Ghost or on your iPhone. Destructive commands always ask.",
    },
    skydive: {
      tone: "partial",
      headline: "Watch & press Stop",
      detail: "Starts acting while you speak; you watch the cursor and hit Stop to interrupt.",
    },
    codexPet: {
      tone: "partial",
      headline: "Notification badge only",
      detail: "Alerts you when a session waits, then hands you back to the host app.",
    },
  },
  {
    aspect: "iPhone & macOS",
    ironpet: {
      tone: "yes",
      headline: "macOS 14+ & iPhone",
      detail: "Direct over Wi-Fi or Tailscale worldwide. Standalone on-phone agent coming soon.",
    },
    skydive: {
      tone: "no",
      headline: "macOS 26+ Mac only",
      detail: "No iPhone companion; Pro access excludes EEA, UK, and Switzerland at launch.",
    },
    codexPet: {
      tone: "no",
      headline: "Desktop only",
      detail: "No iPhone remote approvals, voice chat, or Lock Screen Live Activity.",
    },
  },
  {
    aspect: "Open source & privacy",
    ironpet: {
      tone: "yes",
      headline: "MIT license, zero app telemetry",
      detail: "Inspect every line on GitHub. Zero analytics in the app, and every capability is opt-in.",
    },
    skydive: {
      tone: "no",
      headline: "Closed source",
      detail: "Proprietary cloud assistant bundled inside ChatGPT for macOS.",
    },
    codexPet: {
      tone: "partial",
      headline: "Closed app, open sprites",
      detail: "Codex app is closed source; its open sprite format also works natively in ironpet.",
    },
  },
];

function PillarIcon({ tone }: { tone: "free" | "local" | "open" }) {
  if (tone === "free") {
    return (
      <svg width={18} height={18} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
        <path d="M12 2v20M17 5H9.5a3.5 3.5 0 0 0 0 7h5a3.5 3.5 0 0 1 0 7H6" />
      </svg>
    );
  }
  if (tone === "local") {
    return (
      <svg width={18} height={18} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
        <rect x="4" y="11" width="16" height="10" rx="2" />
        <path d="M8 11V7a4 4 0 0 1 8 0v4" />
      </svg>
    );
  }
  return (
    <svg width={18} height={18} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <circle cx="12" cy="12" r="3" />
      <path d="M12 2v4M12 18v4M4.93 4.93l2.83 2.83M16.24 16.24l2.83 2.83M2 12h4M18 12h4M4.93 19.07l2.83-2.83M16.24 7.76l2.83-2.83" />
    </svg>
  );
}

function StatusMark({ tone }: { tone: StatusTone }) {
  if (tone === "yes") {
    return (
      <span className="compare-mark is-yes" aria-hidden="true">
        <svg width={12} height={12} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={2.4} strokeLinecap="round" strokeLinejoin="round">
          <path d="M3.2 8.4l3.1 3.1 6.5-6.8" />
        </svg>
      </span>
    );
  }
  if (tone === "paid") {
    return (
      <span className="compare-mark is-paid" aria-hidden="true">
        $
      </span>
    );
  }
  if (tone === "partial") {
    return (
      <span className="compare-mark is-partial" aria-hidden="true">
        <svg width={10} height={10} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={2.4} strokeLinecap="round">
          <path d="M3.5 8h9" />
        </svg>
      </span>
    );
  }
  return (
    <span className="compare-mark is-no" aria-hidden="true">
      <svg width={10} height={10} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={2.4} strokeLinecap="round">
        <path d="M4.2 4.2l7.6 7.6M11.8 4.2l-7.6 7.6" />
      </svg>
    </span>
  );
}

function CellContent({ cell }: { cell: CompareCell }) {
  return (
    <div className="compare-cell">
      <div className="compare-cell-head">
        <StatusMark tone={cell.tone} />
        <span className="compare-cell-title">{cell.headline}</span>
      </div>
      <p className="compare-cell-detail">{cell.detail}</p>
    </div>
  );
}

export function ComparisonSection() {
  return (
    <div className="compare-stack">
      {/* Visual proof strip: Free + Local + Open */}
      <div className="compare-pillars" role="list" aria-label="ironpet core advantages">
        {pillars.map((pillar) => (
          <div key={pillar.title} className={`compare-pillar is-${pillar.tone}`} role="listitem">
            <div className="compare-pillar-top">
              <span className="compare-pillar-icon">
                <PillarIcon tone={pillar.tone} />
              </span>
              <span className="compare-pillar-tag">{pillar.tag}</span>
            </div>
            <h3 className="compare-pillar-title">{pillar.title}</h3>
            <p className="compare-pillar-body">{pillar.body}</p>
          </div>
        ))}
      </div>

      {/* Side-by-side comparison matrix */}
      <div className="compare-wrap">
        <table className="compare-table">
          <thead>
            <tr>
              <th scope="col" className="compare-col-aspect">
                <span className="compare-col-kicker">Side by side</span>
              </th>
              <th scope="col" className="is-ironpet">
                <div className="compare-head-row">
                  <span className="compare-head-brand">
                    <img src="/icon.png" alt="" width={22} height={22} />
                    <span>ironpet</span>
                  </span>
                  <span className="compare-head-pill is-free">Free · Local</span>
                </div>
                <span className="compare-head-sub">MIT open source · Your Mac only</span>
              </th>
              <th scope="col">
                <div className="compare-head-row">
                  <span className="compare-head-brand">OpenAI Skydive</span>
                  <span className="compare-head-pill is-paid">Paid</span>
                </div>
                <span className="compare-head-sub">ChatGPT Pro ($100 to $500/mo) · Cloud</span>
              </th>
              <th scope="col">
                <div className="compare-head-row">
                  <span className="compare-head-brand">Codex Pet</span>
                  <span className="compare-head-pill is-muted">Status pet</span>
                </div>
                <span className="compare-head-sub">Codex desktop companion</span>
              </th>
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.aspect}>
                <th scope="row">{row.aspect}</th>
                <td className="is-ironpet" data-label="ironpet">
                  <CellContent cell={row.ironpet} />
                </td>
                <td data-label="OpenAI Skydive">
                  <CellContent cell={row.skydive} />
                </td>
                <td data-label="Codex Pet">
                  <CellContent cell={row.codexPet} />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <p className="compare-footnote">
        Already have a Codex pet you love? Drop your <code>.codex-pet.zip</code> or <code>~/.codex/pets</code> folder
        into ironpet and bring it right along. Read the full breakdown:{" "}
        <a href="/vs/openai-skydive/">ironpet vs OpenAI Skydive</a> ·{" "}
        <a href="/vs/codex-pet/">ironpet vs Codex Pet</a>.
      </p>
    </div>
  );
}
