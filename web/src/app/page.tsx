import Link from "next/link";
import { GhostDemo } from "@/components/ghost/GhostDemo";
import { DownloadButtons } from "@/components/DownloadButtons";
import { type Clip, FeatureVideo } from "@/components/FeatureVideo";
import { getFaq } from "@/lib/content";
import { latestRelease } from "@/lib/release";
import { site } from "@/lib/site";

const privacy = [
  { label: "Your notes and conversations", value: "On your device" },
  { label: "ironpet servers", value: "None" },
  { label: "Extra accounts to create", value: "None" },
  { label: "Anything that phones home", value: "Off until you turn it on" },
  { label: "Analytics", value: "None" },
];

const windowClip = { width: 1752, height: 1312 };

const troubles = [
  "what was promised in the meeting",
  "jumping between different tools",
  "what your agents are doing",
  "preparing for the next meeting",
  "how close you are to the quarter",
  "the same boring work, again",
  "who you spoke to six months ago",
];

const problems: { title: string; body: string; clip: Clip }[] = [
  {
    title: "What was promised in the meeting",
    body: "After the call, the promises don't disappear into a doc you won't reopen. Your pet writes down what was agreed and keeps it in front of you until it's done.",
    clip: {
      name: "inbox",
      ...windowClip,
      label: "Follow-ups from a meeting arrive beside the pet, and one is marked done",
    },
  },
  {
    title: "Jumping between different tools",
    body: "Mail, chat, issues, notes, agents. Ask your pet. The follow-up shows up beside you, in one place.",
    clip: {
      name: "chat",
      ...windowClip,
      label: "A conversation with the pet, instead of another tool to check",
    },
  },
  {
    title: "What your agents are doing",
    body: "You start one task, then another, then go do something else. Your pet tells you who finished, who got stuck, and who has been waiting on you the whole time.",
    clip: {
      name: "agents",
      ...windowClip,
      label: "Several agents working: one waiting, one stuck, two finished",
    },
  },
  {
    title: "Preparing for the next meeting",
    body: "Before you walk in, ask who you're seeing and what you still owe them. Your pet already has the last conversation and the open follow-ups.",
    clip: {
      name: "welcome",
      width: 1054,
      height: 684,
      label: "The pet sums up what is waiting before you go into the next thing",
    },
  },
  {
    title: "How close you are to the quarter",
    body: "Ask where things stand. Your pet can keep a small board beside you: what's open, what's stuck, what already shipped. It refreshes while you work.",
    clip: {
      name: "dashboards",
      ...windowClip,
      label: "A small board of what needs attention, sitting beside the pet",
    },
  },
  {
    title: "The same boring work, again",
    body: "The weekly check. The “tell me when this changes.” Say it once. Your pet keeps doing it, and only taps you when something actually needs you.",
    clip: {
      name: "alerts",
      ...windowClip,
      label: "Something the pet was watching changes, and it tells you",
    },
  },
  {
    title: "Who you spoke to six months ago",
    body: "That person, that project, that half-remembered thread. Ask. Your pet kept who they are, what you worked on, and what you decided.",
    clip: {
      name: "memory",
      ...windowClip,
      label: "A page about a person from an earlier conversation, linked to their project",
    },
  },
];

export default async function Home() {
  const release = await latestRelease();
  const faq = getFaq().slice(0, 5);

  return (
    <>
      <section className="hero">
        <div className="hero-glow" aria-hidden="true" />
        <div className="hero-copy">
          <p className="eyebrow">your coding agent, looking after the rest</p>
          <h1>Having trouble keeping up?</h1>
          <ul className="trouble-list">
            {troubles.map((item) => (
              <li key={item}>{item}</li>
            ))}
          </ul>
          <p className="lede">
            Make your coding agent an intelligent personal assistant. One that proactively looks after all of this.
          </p>
          <DownloadButtons release={release} />
        </div>
        <GhostDemo />
      </section>

      <section className="section" aria-labelledby="problems-title">
        <h2 id="problems-title" className="section-title">
          Your pet already has it.
        </h2>
        <div className="features">
          {problems.map((problem) => (
            <article key={problem.title} className="feature">
              <div className="feature-copy">
                <h3>{problem.title}</h3>
                <p>{problem.body}</p>
              </div>
              <figure className="feature-shot is-clip">
                <FeatureVideo clip={problem.clip} />
              </figure>
            </article>
          ))}
        </div>
      </section>

      <section className="section privacy" aria-labelledby="privacy-title">
        <div className="privacy-copy">
          <h2 id="privacy-title">It stays with you.</h2>
          <p>
            Your assistant lives on your device and keeps what it knows there. It uses the sign-in your agents already
            have. Anything that would leave your device stays off until you turn it on.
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
        <DownloadButtons release={release} centered />
      </section>
    </>
  );
}
