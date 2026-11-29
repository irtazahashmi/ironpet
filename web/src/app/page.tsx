import Link from "next/link";
import { GhostDemo } from "@/components/ghost/GhostDemo";
import { DownloadButtons } from "@/components/DownloadButtons";
import { type Clip, FeatureVideo } from "@/components/FeatureVideo";
import { getFaq } from "@/lib/content";
import { latestRelease } from "@/lib/release";
import { site } from "@/lib/site";

const privacy = [
  { label: "Your notes, chats and inbox", value: "On your device" },
  { label: "ironpet servers", value: "None" },
  { label: "Extra accounts to create", value: "None" },
  { label: "Optional network features", value: "Off until you turn them on" },
  { label: "Analytics", value: "None" },
];

const windowClip = { width: 1752, height: 1312 };

const pillars: {
  title: string;
  problem: string;
  body: string;
  clip: Clip;
  links: { href: string; label: string }[];
}[] = [
  {
    title: "Looks after what needs you",
    problem:
      "Promises from a meeting. An email waiting on a reply. Another tab with an open thread. You are the one carrying it all.",
    body: "Record a call to get a summary with your action items, let watchers flag messages that need a reply, and review everything in one Inbox. Step away from your desk and your pet sums up what arrived while you were gone.",
    clip: {
      name: "inbox",
      ...windowClip,
      label: "Meeting action items and an email from the Gmail watcher arrive in the Inbox, and one is marked done",
    },
    links: [
      { href: "/docs/inbox/", label: "Inbox" },
      { href: "/docs/meetings/", label: "Meetings" },
    ],
  },
  {
    title: "Remembers the people and the context",
    problem:
      "The next meeting starts in ten minutes. Or you need the person you spoke to six months ago about that project.",
    body: "Your pet learns automatically from your chats and meeting summaries, keeping editable pages for every person, project and topic on your device. Before a call, just ask who you're seeing and what you still owe them.",
    clip: {
      name: "memory",
      ...windowClip,
      label: "A Memory page about a person from an earlier conversation, linked to their project",
    },
    links: [{ href: "/docs/memory/", label: "Memory" }],
  },
  {
    title: "Keeps the boring work running",
    problem:
      "The same weekly check. Watching whether something changed. Taking a break before four hours vanish.",
    body: "Tell your pet once in plain language: check a page every Monday, watch for an update, or remind you to drink water while you work. It runs in the background, taps you only when something changes, and can build a small live board in the sidebar.",
    clip: {
      name: "pet",
      width: 1054,
      height: 746,
      label: "The pet runs a reminder and drinks water beside a bubble with Done and Snooze buttons",
    },
    links: [
      { href: "/docs/automations/", label: "Automations" },
      { href: "/docs/dashboards/", label: "Dashboards" },
    ],
  },
];

const howItWorks = [
  {
    title: "Click, type, talk or point",
    body: "Your pet floats above your windows. Click it (or press ⌥⌘G) to chat, dictate with your voice, or ask about what's on your screen.",
    href: "/docs/using-ironpet/",
  },
  {
    title: "Takes meeting notes locally",
    body: "Opt-in transcripts and summaries with speaker recognition on your Mac, turning your commitments straight into Inbox items.",
    href: "/docs/meetings/",
  },
  {
    title: "Comes with you",
    body: "Pair the iPhone app over your Wi-Fi or Tailscale, or connect a Telegram bot to check your Inbox and chat away from your desk.",
    href: "/docs/iphone/",
  },
  {
    title: "Uses the AI tool you already have",
    body: "Connects to Claude Code, Cursor, Codex or Gemini CLI through your existing sign-in, with no ironpet subscription or extra keys.",
    href: "/docs/getting-started/",
  },
];

const homeFaqQuestions = new Set([
  "What is ironpet?",
  "Is it only for coding agents?",
  "Does it need API keys, and what does it cost?",
  "Does it work on iPhone?",
  "Can I change the pet?",
]);

export default async function Home() {
  const release = await latestRelease();
  const allFaq = getFaq();
  const faq = allFaq.filter((item) => homeFaqQuestions.has(item.q));

  return (
    <>
      <section className="hero">
        <div className="hero-glow" aria-hidden="true" />
        <div className="hero-copy">
          <p className="eyebrow">a personal assistant that lives on your device</p>
          <h1>A little assistant that looks after the rest.</h1>
          <p className="lede">
            ironpet puts a pet beside your windows that catches what you promised in meetings, remembers the people and
            context behind your work, and runs the checks you keep forgetting. Powered by the AI assistant you already
            use, with no extra account.
          </p>
          <DownloadButtons release={release} secondary={{ href: "/docs/", label: "Read the docs" }} />
          <p className="hero-bridge">
            <Link className="text-link" href="/developers/">
              Running coding agents like Cursor or Claude Code? See the developer page →
            </Link>
          </p>
        </div>
        <GhostDemo mode="assistant" />
      </section>

      <section className="section" aria-labelledby="pillars-title">
        <h2 id="pillars-title" className="section-title">
          What it takes off your plate
        </h2>
        <div className="features">
          {pillars.map((pillar) => (
            <article key={pillar.title} className="feature">
              <div className="feature-copy">
                <h3>{pillar.title}</h3>
                <p className="pillar-problem">{pillar.problem}</p>
                <p>{pillar.body}</p>
                <div className="feature-links">
                  {pillar.links.map((link) => (
                    <Link key={link.href} className="text-link" href={link.href}>
                      {link.label} →
                    </Link>
                  ))}
                </div>
              </div>
              <figure className="feature-shot is-clip">
                <FeatureVideo clip={pillar.clip} />
              </figure>
            </article>
          ))}
        </div>

        <div className="more how-grid">
          {howItWorks.map((item) => (
            <Link key={item.title} href={item.href} className="more-item">
              <h3>{item.title}</h3>
              <p>{item.body}</p>
            </Link>
          ))}
        </div>
      </section>

      <section className="section privacy" aria-labelledby="privacy-title">
        <div className="privacy-copy">
          <h2 id="privacy-title">Stays with you</h2>
          <p>
            Your assistant runs on your device and keeps its notes, memory and inbox there. Chat uses the sign-in your
            existing AI tool already has (such as Claude Code, Cursor, Codex or Gemini CLI), and optional features like
            voice, meetings, Telegram and iPhone sync stay off until you turn them on.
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

      <section className="section pets" aria-labelledby="pets-title">
        <h2 id="pets-title" className="section-title">
          Pick your pet.
        </h2>
        <p className="muted pets-copy">Same assistant, different face. Pick one of six, or ask for a new one.</p>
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
        <h2 id="cta-title">Put it beside you.</h2>
        <DownloadButtons release={release} centered secondary={{ href: "/docs/", label: "Read the docs" }} />
      </section>
    </>
  );
}
