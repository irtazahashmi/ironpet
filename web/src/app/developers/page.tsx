import type { Metadata } from "next";
import Link from "next/link";
import { DownloadButtons } from "@/components/DownloadButtons";
import { type Clip, FeatureVideo } from "@/components/FeatureVideo";
import { GhostDemo } from "@/components/ghost/GhostDemo";
import { latestRelease } from "@/lib/release";
import { agents, site } from "@/lib/site";

export const metadata: Metadata = {
  title: "For developers",
  description:
    "ironpet watches Cursor, Claude Code, Codex and other coding agents through non-blocking hooks, puts every ACP approval in front of you, and builds live sidebar dashboards. Free and open source.",
};

const windowClip = { width: 1752, height: 1312 };

const features: {
  title: string;
  problem: string;
  body: string;
  clip: Clip;
  links: { href: string; label: string }[];
}[] = [
  {
    title: "Knows what every agent is doing.",
    problem:
      "Four tabs across Cursor, Claude Code and Codex. One is stuck waiting on you, one failed ten minutes ago, and you have no idea which tab it's in.",
    body: "Lightweight hooks report every session to your pet. It shows the most urgent state first (needs input, failed, done or working), sums up what each agent did in a bubble, and a click jumps straight to its terminal tab or editor.",
    clip: {
      name: "agents",
      ...windowClip,
      label: "The Agents section as four agents work: one asks for input, one fails and two finish",
    },
    links: [{ href: "/docs/agents/", label: "Watching agents" }],
  },
  {
    title: "Chat and approvals from anywhere.",
    problem:
      "Switching windows, hunting for the right repo, and re-explaining context every time you want to ask an agent one thing.",
    body: "Press ⌥⌘G from any app to chat over the Agent Client Protocol with shared memory, screen context and your ~/.cursor/mcp.json servers. When an agent asks to edit a file or run a command, you get a card beside your pet (Allow with ⌘↩), or on your paired iPhone when away from your desk.",
    clip: {
      name: "chat",
      ...windowClip,
      label: "A chat about a flaky test: the agent runs commands, asks before running one, and reports that the test passes",
    },
    links: [
      { href: "/docs/chat/", label: "Chat and approvals" },
      { href: "/docs/iphone/", label: "iPhone approvals" },
    ],
  },
  {
    title: "Catches CI, reviews and Sentry before they go stale.",
    problem:
      "A PR breaks CI or a Sentry issue spikes while you're deep in another branch, and you only notice an hour later.",
    body: "Opt in to GitHub and Sentry alerts and your pet taps you when CI fails or passes, a review arrives, or an issue escalates. Click Ask on any alert to launch an agent chat that looks into it right away.",
    clip: {
      name: "alerts",
      ...windowClip,
      label: "Pull request alerts arrive, then the pet explains in the chat why CI failed",
    },
    links: [{ href: "/docs/alerts/", label: "Alerts" }],
  },
  {
    title: "Parallel pets for parallel workstreams.",
    problem:
      "Running two agents on different tasks in one thread mixes models, instructions and approval prompts.",
    body: "One pet watches all your agents and its chat can switch between them. Add more and each runs a chat of its own with its own harness, model and instructions: Bunny can work in Claude Code while Ghost works in Cursor, each asking you in its own bubble.",
    clip: {
      name: "multi",
      width: 1054,
      height: 1060,
      label: "Ghost finishes a task while Bunny asks before running a command",
    },
    links: [{ href: "/docs/pets/#several-pets", label: "Several pets" }],
  },
  {
    title: "Dashboards and scriptable automations.",
    problem:
      "Checking the same repos, PR queues and background jobs by hand every morning.",
    body: "Ask your agent for a watcher, scheduled job or a native sidebar dashboard (such as a live board of agents waiting on you and failed CI). It writes the script and refreshes it in the background while you work.",
    clip: {
      name: "dashboards",
      ...windowClip,
      label: "A Work dashboard in the sidebar with agent counts, items that need you and a weekly chart",
    },
    links: [
      { href: "/docs/dashboards/", label: "Dashboards" },
      { href: "/docs/automations/", label: "Automations" },
    ],
  },
];

const architecture = [
  { label: "Hook overhead", value: "Non-blocking (1 s timeout, always exits 0)" },
  { label: "Local transport", value: "HTTP on 127.0.0.1 with bearer token" },
  { label: "Chat protocol", value: "ACP over stdio (bundled adapters)" },
  { label: "API keys & billing", value: "None, reuses your agent logins" },
  { label: "MCP servers", value: "Shares ~/.cursor/mcp.json across folders" },
  { label: "Storage & license", value: "~/.ironpet (local) · MIT" },
];

export default async function DevelopersPage() {
  const release = await latestRelease();

  return (
    <>
      <section className="hero">
        <div className="hero-glow" aria-hidden="true" />
        <div className="hero-copy">
          <p className="eyebrow">for developers running coding agents</p>
          <h1>Your agents work. Your pet keeps watch.</h1>
          <p className="lede">
            You start a task in Cursor, another in Claude Code, and go do something else. Come back twenty minutes later
            and one finished in the first two minutes, while another has been waiting the whole time for you to approve
            a command. ironpet sits on your desktop, stays out of the way, and tells you when an agent needs you.
          </p>
          <DownloadButtons release={release} showBrew />
          <p className="hero-bridge">
            <Link className="text-link" href="/">
              Want the personal assistant overview too? Back to home →
            </Link>
          </p>
        </div>
        <GhostDemo mode="developer" />
      </section>

      <section className="section" aria-labelledby="features-title">
        <h2 id="features-title" className="section-title">
          What your pet solves for agents
        </h2>
        <div className="features">
          {features.map((f) => (
            <article key={f.title} className="feature">
              <div className="feature-copy">
                <h3>{f.title}</h3>
                <p className="pillar-problem">{f.problem}</p>
                <p>{f.body}</p>
                <div className="feature-links">
                  {f.links.map((link) => (
                    <Link key={link.href} className="text-link" href={link.href}>
                      {link.label} →
                    </Link>
                  ))}
                </div>
              </div>
              <figure className="feature-shot is-clip">
                <FeatureVideo clip={f.clip} />
              </figure>
            </article>
          ))}
        </div>
      </section>

      <section className="section privacy" aria-labelledby="architecture-title">
        <div className="privacy-copy">
          <h2 id="architecture-title">How it works under the hood</h2>
          <p>
            Hooks only observe sessions you started yourself, never block an agent, and back up any config file before
            merging. Chat stays alive over ACP stdio using bundled adapters for Claude Code, Codex and Pi, with zero API
            keys of its own. Approvals mirror the agent's own permission requests, and nothing outside{" "}
            <code>~/.ironpet</code> changes until you say start.
          </p>
          <div className="feature-links">
            <a className="text-link" href={site.security}>
              SECURITY.md →
            </a>
            <a className="text-link" href={site.spec}>
              SPEC.md →
            </a>
          </div>
        </div>
        <dl className="privacy-table">
          {architecture.map((row) => (
            <div key={row.label}>
              <dt>{row.label}</dt>
              <dd>{row.value}</dd>
            </div>
          ))}
        </dl>
      </section>

      <section className="section works-with" aria-labelledby="agents-title">
        <h2 id="agents-title" className="section-title">
          Works with the agents you already use
        </h2>
        <ul className="agent-list">
          {agents.map((a) => (
            <li key={a}>{a}</li>
          ))}
        </ul>
        <p className="muted">
          And any other agent in the{" "}
          <a href="https://github.com/agentclientprotocol/registry" className="text-link">
            ACP registry
          </a>{" "}
          that you have installed.
        </p>
      </section>

      <section className="section cta" aria-labelledby="cta-title">
        <h2 id="cta-title">Your pet is one download away.</h2>
        <p className="muted pets-copy">
          Free and open source. Needs macOS 14 or later and at least one coding agent, signed in.
        </p>
        <DownloadButtons release={release} centered showBrew />
      </section>
    </>
  );
}
