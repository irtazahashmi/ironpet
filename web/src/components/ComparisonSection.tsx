const rows = [
  {
    aspect: "Price",
    ironpet: "$0 — MIT open source. Uses the AI CLI/account you already have.",
    cloud: "$20–$200/mo across separate chat, meeting, and automation subscriptions.",
  },
  {
    aspect: "Where data lives",
    ironpet: "Local on your Mac (~/.ironpet SQLite + Markdown). Zero ironpet cloud servers.",
    cloud: "Uploaded to vendor clouds, synced to hosted accounts.",
  },
  {
    aspect: "Models & coding agents",
    ironpet: "Claude Code, Cursor, Codex, Gemini CLI, Copilot, Pi, OpenCode.",
    cloud: "Locked to one provider's app and limits.",
  },
  {
    aspect: "Risky actions",
    ironpet: "Allow / Deny right beside your pet or on iPhone. Destructive commands always ask.",
    cloud: "Varies by tool; often hidden inside terminal tabs or background runs.",
  },
  {
    aspect: "iPhone companion",
    ironpet: "Direct over your own Wi-Fi or Tailscale. No account or relay cloud.",
    cloud: "Requires vendor cloud account and server sync.",
  },
  {
    aspect: "Open source & privacy",
    ironpet: "MIT license. Zero analytics or telemetry. Every feature opt-in.",
    cloud: "Closed source; telemetry and training policies vary.",
  },
  {
    aspect: "Setup",
    ironpet: "Download Mac DMG (or Homebrew) and connect an AI tool you already use.",
    cloud: "Sign in on the web with zero local setup.",
  },
];

export function ComparisonSection() {
  return (
    <div className="compare-wrap">
      <table className="compare-table">
        <thead>
          <tr>
            <th scope="col">
              <span className="sr-only">Category</span>
            </th>
            <th scope="col" className="is-ironpet">
              <span className="compare-head-brand">
                <img src="/icon.png" alt="" width={20} height={20} />
                <span>ironpet</span>
              </span>
              <span className="compare-head-sub">Local · Free · MIT</span>
            </th>
            <th scope="col">
              <span className="compare-head-brand">Cloud AI assistants &amp; separate tools</span>
              <span className="compare-head-sub">Hosted subscriptions</span>
            </th>
          </tr>
        </thead>
        <tbody>
          {rows.map((row) => (
            <tr key={row.aspect}>
              <th scope="row">{row.aspect}</th>
              <td className="is-ironpet" data-label="ironpet">
                {row.ironpet}
              </td>
              <td data-label="Cloud AI & separate tools">{row.cloud}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
