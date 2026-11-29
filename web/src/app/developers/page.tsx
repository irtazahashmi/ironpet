import type { Metadata } from "next";
import Link from "next/link";
import { DownloadButtons } from "@/components/DownloadButtons";
import { type Clip, FeatureVideo } from "@/components/FeatureVideo";
import { latestRelease } from "@/lib/release";
import { agents, site } from "@/lib/site";

export const metadata: Metadata = {
  title: "For developers",
  description:
    "ironpet watches Cursor, Claude Code, Codex and other coding agents, puts every approval in front of you, and chats with them from your desktop. Free and open source.",
};

const windowClip = { width: 1752, height: 1312 };

const features: { title: string; body: string; clip: Clip; link: { href: string; label: string } }[] = [
  {
    title: "Knows what every agent is doing.",
    body: "Sessions from Cursor, Claude Code, Codex, Gemini CLI, GitHub Copilot and Pi report to your pet through hooks. It shows the most urgent one — needs input, failed, done or working — and tells you in a bubble what the agent did. Click a session to jump to its terminal tab or editor.",
    clip: { name: "agents", ...windowClip, label: "The Agents section as four agents work: one asks for input, one fails and two finish" },
    link: { href: "/docs/agents/", label: "Watching agents" },
  },
  {
    title: "Puts every request in front of you.",
    body: "Press ⌥⌘G to chat with any agent that speaks the Agent Client Protocol, in your current project. When the agent asks before editing a file or running a command, you get a card with the agent's own options. Allow with ⌘↩.",
    clip: { name: "chat", ...windowClip, label: "A chat about a flaky test: the agent runs commands, asks before running one, and reports that the test passes" },
    link: { href: "/docs/chat/", label: "Chat and approvals" },
  },
  {
    title: "Catches CI, reviews and Sentry.",
    body: "Opt in to GitHub and Sentry alerts and your pet tells you when CI fails or passes, a review comes in, or an issue escalates. The Ask button on any alert starts a chat that looks into it.",
    clip: { name: "alerts", ...windowClip, label: "Pull request alerts arrive, then the pet explains in the chat why CI failed" },
    link: { href: "/docs/alerts/", label: "Alerts" },
  },
  {
    title: "Add more pets if you like.",
    body: "One pet watches all your agents and its chat can switch between them. Add more and each runs a chat of its own, with its own harness, model and instructions: Bunny can work in Claude Code while Ghost works in Cursor, each asking you in its own bubble.",
    clip: { name: "multi", width: 1054, height: 1060, label: "Ghost finishes a task while Bunny asks before running a command" },
    link: { href: "/docs/pets/#several-pets", label: "Several pets" },
  },
];

export default async function DevelopersPage() {
  const release = await latestRelease();

  return (
    <>
      <section className="hero">
        <div className="hero-glow" aria-hidden="true" />
        <div className="hero-copy">
          <p className="eyebrow">for people who run coding agents</p>
          <h1>Your agents work. Your pet keeps watch.</h1>
          <p className="lede">
            You start a task in Cursor, another in Claude Code, and go do something else. Come back twenty minutes later
            and one finished in the first two minutes — while another has been waiting the whole time for you to approve
            a command. ironpet sits on your desktop, stays out of the way, and tells you when an agent needs you.
          </p>
          <DownloadButtons release={release} />
          <p className="hero-bridge">
            <Link className="text-link" href="/">
              ironpet is also a personal assistant →
            </Link>
          </p>
        </div>
      </section>

      <section className="section" aria-labelledby="features-title">
        <h2 id="features-title" className="section-title">
          What your pet does for agents
        </h2>
        <div className="features">
          {features.map((f) => (
            <article key={f.title} className="feature">
              <div className="feature-copy">
                <h3>{f.title}</h3>
                <p>{f.body}</p>
                <Link className="text-link" href={f.link.href}>
                  {f.link.label} →
                </Link>
              </div>
              <figure className="feature-shot is-clip">
                <FeatureVideo clip={f.clip} />
              </figure>
            </article>
          ))}
        </div>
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
          Free and open source. Needs macOS 14 or later and at least one coding agent, signed in.{" "}
          <a className="text-link" href={site.security}>
            Privacy and security →
          </a>
        </p>
        <DownloadButtons release={release} centered />
      </section>
    </>
  );
}
