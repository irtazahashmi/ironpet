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

/** Core product pillars: what ironpet stands for, not a feature catalog. */
const pillars: { title: string; problem: string; body: string; clip: Clip }[] = [
  {
    title: "Looks after what needs you",
    problem:
      "Promises from the meeting. An agent waiting on you. Another tool with the open thread. You are the one carrying it all.",
    body: "Your pet catches you up when you come back, keeps follow-ups in one place, and tells you when something — or someone — is waiting.",
    clip: {
      name: "welcome",
      width: 1054,
      height: 684,
      label: "The pet sums up what needs you when you come back",
    },
  },
  {
    title: "Remembers the people and the context",
    problem:
      "The next meeting starts in ten minutes. Or you need the person you spoke to six months ago about that cool project.",
    body: "Ask who you're seeing and what you still owe them. Your pet kept who they are, what you worked on, and what you decided.",
    clip: {
      name: "memory",
      ...windowClip,
      label: "A page about a person from an earlier conversation, linked to their project",
    },
  },
  {
    title: "Keeps the boring work running",
    problem: "The same weekly check. Watching whether something changed. Wondering how close you are to the quarter.",
    body: "Say it once. Your pet keeps doing it, only taps you when something needs you, and can keep a small board of where things stand.",
    clip: {
      name: "alerts",
      ...windowClip,
      label: "Something the pet was watching changes, and it tells you",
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
          <h1>Make your coding agent a personal assistant.</h1>
          <p className="lede">
            One that proactively looks after the stuff you need to do — follow-ups, people, agents, and the work that
            keeps slipping — so you stop hunting for it.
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

      <section className="section" aria-labelledby="pillars-title">
        <h2 id="pillars-title" className="section-title">
          How it looks after you
        </h2>
        <div className="features">
          {pillars.map((pillar) => (
            <article key={pillar.title} className="feature">
              <div className="feature-copy">
                <h3>{pillar.title}</h3>
                <p className="pillar-problem">{pillar.problem}</p>
                <p>{pillar.body}</p>
              </div>
              <figure className="feature-shot is-clip">
                <FeatureVideo clip={pillar.clip} />
              </figure>
            </article>
          ))}
        </div>
      </section>

      <section className="section privacy" aria-labelledby="privacy-title">
        <div className="privacy-copy">
          <h2 id="privacy-title">Stays with you</h2>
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
