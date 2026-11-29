import Link from "next/link";
import { GhostDemo } from "@/components/ghost/GhostDemo";
import { DownloadButtons } from "@/components/DownloadButtons";
import { type Clip, FeatureVideo } from "@/components/FeatureVideo";
import { getFaq } from "@/lib/content";
import { latestRelease } from "@/lib/release";
import { agents, site } from "@/lib/site";

const privacy = [
  { label: "Your chats, memory and inbox", value: "On your Mac" },
  { label: "ironpet servers", value: "None" },
  { label: "API keys", value: "None. Your agents' own sign-in" },
  { label: "Network integrations", value: "Off until you turn them on" },
  { label: "Analytics", value: "None" },
];

const windowClip = { width: 1752, height: 1312 };

const features: { title: string; body: string; clip: Clip; link: { href: string; label: string } }[] = [
  {
    title: "Catches you up.",
    body: "Step away, and your pet sums up what needs you in one bubble: who's waiting, what failed, what finished. Action items from meetings and what your watchers find wait in one Inbox until you mark them done.",
    clip: { name: "welcome", width: 1054, height: 684, label: "The pet waves with a welcome back bubble listing what happened while you were away" },
    link: { href: "/docs/using-ironpet/#welcome-back", label: "Welcome back" },
  },
  {
    title: "Remembers what matters.",
    body: "When a chat goes quiet, your pet saves the lasting facts about you, your projects and the people you work with as notes you can read and edit. Every new chat starts with them.",
    clip: { name: "memory", ...windowClip, label: "After a chat about Maya, the Memory section gains a page about her, linked to her project" },
    link: { href: "/docs/memory/", label: "Memory" },
  },
  {
    title: "Takes notes and watches for you.",
    body: "Record and transcribe meetings, then get a summary with action items. Ask for reminders, watchers and scheduled jobs, and your pet keeps an eye on them while you work.",
    clip: { name: "inbox", ...windowClip, label: "Meeting action items and an email from the Gmail watcher arrive in the Inbox, and one is marked done" },
    link: { href: "/docs/meetings/", label: "Meetings and automations" },
  },
  {
    title: "Hands hard work to agents.",
    body: "When the work needs a coding agent, press ⌥⌘G and your pet chats with Cursor, Claude Code, Codex and more. Edits and commands wait for Allow or Deny, right in the chat or in a bubble beside your pet.",
    clip: { name: "chat", ...windowClip, label: "A chat about a flaky test: the agent runs commands, asks before running one, and reports that the test passes" },
    link: { href: "/developers/", label: "For developers" },
  },
  {
    title: "Looks after you, too.",
    body: "Water, stretch and eye breaks, counted only while you're at the keyboard. While an agent works they come a little early, so you take the break while you'd be waiting anyway. Your pet drinks along with you.",
    clip: { name: "pet", width: 1054, height: 746, label: "The pet works, cheers when the agent finishes, asks before a command, then drinks water with a break reminder" },
    link: { href: "/docs/automations/", label: "Reminders and automations" },
  },
];

const more = [
  { title: "Listens", body: "Dictate, hear replies read aloud, or talk to the chat with one shortcut.", href: "/docs/voice/" },
  { title: "Sees your screen", body: "⇧⌥⌘G asks about the front window, ⌃⌥⌘G about a region you drag.", href: "/docs/screen/" },
  { title: "Builds dashboards", body: "Ask for a board of what needs you today and it sits in the sidebar.", href: "/docs/dashboards/" },
  { title: "Comes with you", body: "Pair an iPhone to chat, approve and check in away from the Mac.", href: "/docs/iphone/" },
  { title: "Answers on Telegram", body: "Chat with your pet from Telegram when you're away from your desk.", href: "/docs/telegram/" },
];

export default async function Home() {
  const release = await latestRelease();
  const faq = getFaq().slice(0, 5);

  return (
    <>
      <section className="hero">
        <div className="hero-glow" aria-hidden="true" />
        <div className="hero-copy">
          <p className="eyebrow">a personal assistant that lives on your Mac</p>
          <h1>One assistant. On your desktop. With a pet.</h1>
          <p className="lede">
            You juggle chats, meetings and tools that wait in the background. ironpet puts a pet beside you that
            remembers, keeps one inbox, and can talk to your coding agents when the work needs them.
          </p>
          <DownloadButtons release={release} />
          <p className="hero-bridge">
            <Link className="text-link" href="/developers/">
              Building with agents? →
            </Link>
          </p>
        </div>
        <GhostDemo />
      </section>

      <section className="section privacy" aria-labelledby="privacy-title">
        <div className="privacy-copy">
          <h2 id="privacy-title">Private by design.</h2>
          <p>
            Your assistant runs on your Mac and keeps its data there. Chat goes through the sign-in your agents already
            have. Anything that reaches the network, like GitHub alerts, voice or the iPhone app, stays off until you
            turn it on.
          </p>
          <a className="text-link" href={site.security}>
            Read everything ironpet touches →
          </a>
        </div>
        <dl className="privacy-table">
          {privacy.map((row) => (
            <div key={row.label}>
              <dt>{row.label}</dt>
              <dd>{row.value}</dd>
            </div>
          ))}
        </dl>
      </section>

      <section className="section" aria-labelledby="features-title">
        <h2 id="features-title" className="section-title">
          What your assistant does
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
        <div className="more">
          {more.map((m) => (
            <Link key={m.title} href={m.href} className="more-item">
              <h3>{m.title}</h3>
              <p>{m.body}</p>
            </Link>
          ))}
        </div>
      </section>

      <section className="section works-with" aria-labelledby="agents-title">
        <h2 id="agents-title" className="section-title">
          And when the work needs an agent
        </h2>
        <p className="muted pets-copy">
          Your pet can watch and chat with the agents you already use — Cursor, Claude Code, Codex and more.
        </p>
        <ul className="agent-list">
          {agents.slice(0, 4).map((a) => (
            <li key={a}>{a}</li>
          ))}
        </ul>
        <p className="muted">
          <Link className="text-link" href="/developers/">
            See how ironpet works with agents →
          </Link>
        </p>
      </section>

      <section className="section pets" aria-labelledby="pets-title">
        <h2 id="pets-title" className="section-title">
          Not a wolf person?
        </h2>
        <p className="muted pets-copy">Same assistant, different face. Pick one of six pets, or ask your agent to draw you a new one.</p>
        <img
          src="/screenshots/pets.png"
          width={2304}
          height={476}
          alt="The six pets waving: Ghost the direwolf, Mochi the mint wolf, a hamster, a panda, a bunny and a cat"
          loading="lazy"
        />
      </section>

      {faq.length > 0 && (
        <section className="section faq-section" aria-labelledby="faq-title">
          <h2 id="faq-title" className="section-title">
            Questions, answered.
          </h2>
          <div className="faq">
            {faq.map((item) => (
              <details key={item.q}>
                <summary>{item.q}</summary>
                <p>{item.a}</p>
              </details>
            ))}
          </div>
          <Link className="text-link" href="/faq/">
            All questions →
          </Link>
        </section>
      )}

      <section className="section cta" aria-labelledby="cta-title">
        <h2 id="cta-title">Your assistant is one download away.</h2>
        <DownloadButtons release={release} centered />
      </section>
    </>
  );
}
