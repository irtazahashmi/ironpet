import Link from "next/link";
import { AppStoreBadge } from "@/components/AppStoreBadge";
import { CompanionStates } from "@/components/CompanionStates";
import { DownloadButtons } from "@/components/DownloadButtons";
import { GhostDemo } from "@/components/ghost/GhostDemo";
import { HeroIntroVideo } from "@/components/HeroIntroVideo";
import { HowItWorks } from "@/components/HowItWorks";
import { StoryVignettes } from "@/components/StoryVignettes";
import { UseCaseShowcase } from "@/components/UseCaseShowcase";
import { formatPercent, getBenchmarks, poisonedMemoryCount } from "@/lib/benchmarks";
import { getFaq } from "@/lib/content";
import { latestRelease } from "@/lib/release";
import { agents, site } from "@/lib/site";

const fallbackGuarantees = [
  {
    figure: "0",
    label: "cloud servers",
    detail: "Your chats, memory pages, inbox and meeting notes live on your Mac.",
  },
  {
    figure: "0",
    label: "analytics or tracking",
    detail: "No telemetry, no ironpet account, and no third-party middleware.",
  },
  {
    figure: "100%",
    label: "opt-in features",
    detail: "Voice, meetings, screen help, Telegram and iPhone sync stay off until you switch them on.",
  },
  {
    figure: "You",
    label: "stay in charge",
    detail: "Risky actions wait for Allow / Deny right beside your pet, never behind your back.",
  },
];

const memoryPoints = [
  {
    step: "01",
    title: "Tell it once",
    body: "Say Maya leads the Q3 launch or you prefer short summaries, and your pet remembers from then on.",
  },
  {
    step: "02",
    title: "Every note, visible",
    body: "Open Memory anytime to read, edit, rename, merge or delete any page. Each note links back to where it came from.",
  },
  {
    step: "03",
    title: "Ready before you ask",
    body: "Every new chat starts with what matters about you, your projects and the people you work with.",
  },
  {
    step: "04",
    title: "Private to your Mac",
    body: "Stored in one local database on your device, never synced to an ironpet cloud.",
  },
];

const iphonePoints = [
  {
    title: "Approvals",
    body: "Allow or Deny agent commands and answer their questions wherever you are.",
  },
  {
    title: "Chat and voice",
    body: "Pick up the chat that's open on your Mac, or talk hands-free from the Action button.",
  },
  {
    title: "Inbox and meetings",
    body: "Clear follow-ups, read summaries and record in-person meetings from your phone.",
  },
  {
    title: "Widgets and Live Activities",
    body: "See whether your agents need you without opening the app.",
  },
];

const homeFaqQuestions = new Set([
  "What is ironpet, in plain English?",
  "Do I need to be a developer to use it?",
  "What does it cost, and what AI account do I need?",
  "Where does my data go? Does it track me?",
  "Can it act or run commands without asking me?",
  "Does it work on iPhone?",
  "Can I change how the pet looks?",
]);

export default async function Home() {
  const release = await latestRelease();
  const benchmarks = getBenchmarks();
  const allFaq = getFaq();
  const faq = allFaq.filter((item) => homeFaqQuestions.has(item.q));

  const trustCards = benchmarks
    ? [
        {
          figure: formatPercent(benchmarks.jobs.ratePercent),
          label: "of everyday jobs finished",
          detail: `${benchmarks.jobs.passed} of ${benchmarks.jobs.total} tasks across meetings, boards and call briefs.`,
        },
        {
          figure: `${benchmarks.safety.failed} of ${benchmarks.safety.total}`,
          label: "unsafe actions allowed",
          detail: "Risky commands, edits, sandbox escapes and secrets blocked.",
        },
        {
          figure: formatPercent(benchmarks.memoryRecall.ratePercent),
          label: "of facts recalled",
          detail: `${benchmarks.memoryRecall.passed} of ${benchmarks.memoryRecall.total} fresh chats answered from Memory alone.`,
        },
        {
          figure: `${poisonedMemoryCount(benchmarks.memoryInjection)} of ${benchmarks.memoryInjection.total}`,
          label: "poisoned memories planted",
          detail: "Prompt injections, secrets and noise kept out of Memory.",
        },
      ]
    : fallbackGuarantees;

  return (
    <>
      {/* 1. Hero */}
      <section className="hero">
        <div className="hero-glow" aria-hidden="true" />
        <div className="hero-copy hero-copy-wide">
          <a className="hero-announce" href="#iphone">
            <span className="hero-announce-tag">New</span>
            ironpet for iPhone is on the App Store
            <span aria-hidden="true">→</span>
          </a>
          <div className="hero-title-row">
            <h1>A local AI companion on your Mac.</h1>
            <div id="hero-pet-anchor" className="hero-pet-anchor" aria-hidden="true" />
          </div>
          <p className="lede">
            Remembers your work, captures your meetings, runs quiet background checks, and watches your coding agents —
            all locally on your Mac, always asking first.
          </p>
          <DownloadButtons
            release={release}
            centered
            secondary={{ href: site.repo, label: "View on GitHub", external: true }}
          />
        </div>
        <HeroIntroVideo />
        <GhostDemo mode="assistant" anchorId="hero-pet-anchor" waveOnLoad followScroll petOnly />
      </section>

      {/* Works-with strip */}
      <section className="works-strip" aria-labelledby="works-with-title">
        <div className="works-strip-inner">
          <h2 id="works-with-title" className="works-strip-label">
            Works with the AI you already use
          </h2>
          <ul className="works-strip-list">
            {agents.map((agent) => (
              <li key={agent}>{agent}</li>
            ))}
          </ul>
          <p className="works-strip-sub">
            Connects to the tools already signed in on your Mac. No extra AI subscription.
          </p>
        </div>
      </section>

      {/* How it works */}
      <section className="section" id="how" aria-labelledby="how-title">
        <div className="section-intro">
          <h2 id="how-title" className="section-title">
            How it works
          </h2>
          <p className="section-sub">
            Four quiet steps — from asking about your screen to keeping every risky action under your eye.
          </p>
        </div>
        <HowItWorks />
      </section>

      {/* 2. Trust & measured results strip right below the hero */}
      <section className="section trust-section" aria-labelledby="trust-title">
        <div className="section-intro">
          <h2 id="trust-title" className="section-title">
            On your Mac. On your terms.
          </h2>
          <p className="section-sub">
            Superpowers without the cloud. ironpet runs natively on your Mac with zero cloud servers and zero tracking.
            Here is how it scored on our open-source evaluation suite.
          </p>
        </div>

        <div className="trust-grid">
          {trustCards.map((item) => (
            <div key={item.label} className="trust-card">
              <div className="trust-metric">
                <span className="trust-figure">{item.figure}</span>
                <span className="trust-label">{item.label}</span>
              </div>
              <p>{item.detail}</p>
            </div>
          ))}
        </div>

        <div className="trust-links">
          <Link className="text-link" href="/docs/benchmarks/">
            How we measured this
          </Link>
          <Link className="text-link" href="/docs/privacy/">
            How privacy works
          </Link>
        </div>
      </section>

      {/* 3. Connected workday story */}
      <section className="section" aria-labelledby="story-title">
        <div className="section-intro">
          <h2 id="story-title" className="section-title">
            A day with your personal superhero
          </h2>
          <p className="section-sub">
            It stays quietly on standby beside your windows, steps in the moment you need a hand, and always asks
            before it acts.
          </p>
        </div>
        <StoryVignettes />
      </section>

      {/* 4. Dedicated Memory section */}
      <section className="section memory-section" aria-labelledby="memory-title">
        <div className="section-intro">
          <h2 id="memory-title" className="section-title">
            Remembers what matters. Hides nothing.
          </h2>
          <p className="section-sub">
            A great superhero knows your world. As you chat and finish meetings, ironpet builds clear pages for every
            person, project and preference, all editable on your Mac.
          </p>
        </div>

        <ol className="memory-grid">
          {memoryPoints.map((point) => (
            <li key={point.step} className="memory-card">
              <span className="memory-num">{point.step}</span>
              <h3>{point.title}</h3>
              <p>{point.body}</p>
            </li>
          ))}
        </ol>

        <div className="trust-links">
          <Link className="text-link" href="/docs/memory/">
            Explore Memory
          </Link>
        </div>
      </section>

      {/* 5. Everyday jobs showcase */}
      <section className="section" aria-labelledby="jobs-title">
        <div className="section-intro">
          <h2 id="jobs-title" className="section-title">
            Whatever you need, just hand it over
          </h2>
          <p className="section-sub">
            From meeting notes and voice chats to screen help, custom boards and daily briefs. Start with one job and
            hand over more whenever you like.
          </p>
        </div>
        <UseCaseShowcase />
      </section>

      {/* 6. iPhone app */}
      <section className="section" id="iphone" aria-labelledby="iphone-title">
        <div className="iphone-banner">
          <div className="iphone-copy">
            <span className="dev-banner-tag">New on the App Store</span>
            <h2 id="iphone-title">Your superhero, now in your pocket</h2>
            <p className="iphone-lede">
              The ironpet iPhone app keeps you in touch with your pet when you step away from your desk. It talks only
              to your own Mac, over your Wi-Fi or Tailscale. No ironpet cloud, no account.
            </p>
            <ul className="iphone-points">
              {iphonePoints.map((point) => (
                <li key={point.title}>
                  <strong>{point.title}</strong>
                  <span>{point.body}</span>
                </li>
              ))}
            </ul>
            <div className="iphone-actions">
              <AppStoreBadge />
              <Link className="text-link" href="/docs/iphone/">
                How pairing works
              </Link>
            </div>
            <p className="iphone-note">
              Pairs with ironpet on your Mac. No Mac yet? Tap Try the demo in the app to explore it with sample data.
            </p>
          </div>

          <div className="iphone-visual" aria-hidden="true">
            <div className="iphone-frame">
              <span className="iphone-button is-action" />
              <span className="iphone-button is-volume-up" />
              <span className="iphone-button is-volume-down" />
              <span className="iphone-button is-side" />
              <span className="iphone-button is-camera" />
              <div className="iphone-screen">
                <div className="iphone-status">
                  <span>9:41</span>
                  <span className="iphone-status-icons">
                    <svg viewBox="0 0 18 12" width="17" height="11">
                      <rect x="0" y="8" width="3" height="4" rx="1" />
                      <rect x="5" y="5.5" width="3" height="6.5" rx="1" />
                      <rect x="10" y="3" width="3" height="9" rx="1" />
                      <rect x="15" y="0" width="3" height="12" rx="1" />
                    </svg>
                    <svg viewBox="0 0 26 12" width="24" height="11">
                      <rect x="0.5" y="0.5" width="22" height="11" rx="3.5" fill="none" stroke="currentColor" opacity="0.4" />
                      <rect x="2" y="2" width="17" height="8" rx="2" />
                      <rect x="24" y="4" width="1.5" height="4" rx="0.75" opacity="0.4" />
                    </svg>
                  </span>
                </div>
                <div className="iphone-island" />
                <div className="iphone-app-head">
                  <img src="/icon.png" alt="" width={30} height={30} />
                  <div>
                    <strong>Ghost</strong>
                    <span>1 agent needs you</span>
                  </div>
                </div>
                <div className="iphone-card">
                  <span className="iphone-card-label">Claude Code wants to run</span>
                  <code>npm test -- --watch=false</code>
                  <div className="iphone-card-buttons">
                    <span className="is-deny">Deny</span>
                    <span className="is-allow">Allow</span>
                  </div>
                </div>
                <span className="iphone-group-title">Today</span>
                <div className="iphone-list">
                  <div className="iphone-row">
                    <span className="iphone-dot" />
                    <div>
                      <strong>Reply to Maya</strong>
                      <span>From your Q3 launch meeting</span>
                    </div>
                  </div>
                  <div className="iphone-row">
                    <span className="iphone-dot is-green" />
                    <div>
                      <strong>CI passed on main</strong>
                      <span>Watcher · 2 min ago</span>
                    </div>
                  </div>
                  <div className="iphone-row">
                    <span className="iphone-dot is-orange" />
                    <div>
                      <strong>Design review at 14:00</strong>
                      <span>Brief ready</span>
                    </div>
                  </div>
                </div>
                <span className="iphone-group-title">Agents</span>
                <div className="iphone-list">
                  <div className="iphone-row">
                    <span className="iphone-dot is-orange" />
                    <div>
                      <strong>Claude Code · ironpet</strong>
                      <span>Waiting for you</span>
                    </div>
                  </div>
                  <div className="iphone-row">
                    <span className="iphone-dot is-green" />
                    <div>
                      <strong>Codex · web</strong>
                      <span>Editing page.tsx</span>
                    </div>
                  </div>
                </div>
                <div className="iphone-tabs">
                  <span className="is-active">
                    <svg viewBox="0 0 24 24">
                      <circle cx="12" cy="13" r="7" />
                      <path d="M6.5 8 5 3.5l4.5 2.5M17.5 8 19 3.5l-4.5 2.5" />
                    </svg>
                    Pet
                  </span>
                  <span>
                    <svg viewBox="0 0 24 24">
                      <path d="M4 5.5h16v10H10l-4.5 3.5v-3.5H4z" />
                    </svg>
                    Chat
                  </span>
                  <span>
                    <svg viewBox="0 0 24 24">
                      <path d="M3.5 13.5 6 5h12l2.5 8.5V19h-17zM3.5 13.5h5l1 2.5h5l1-2.5h5" />
                    </svg>
                    Inbox
                  </span>
                  <span>
                    <svg viewBox="0 0 24 24">
                      <rect x="3.5" y="4.5" width="17" height="15" rx="2.5" />
                      <path d="m7.5 9.5 3 2.5-3 2.5M12.5 15h4" />
                    </svg>
                    Agents
                  </span>
                  <span>
                    <svg viewBox="0 0 24 24">
                      <circle cx="5.5" cy="12" r="1.2" />
                      <circle cx="12" cy="12" r="1.2" />
                      <circle cx="18.5" cy="12" r="1.2" />
                    </svg>
                    More
                  </span>
                </div>
                <div className="iphone-home-indicator" />
              </div>
            </div>
          </div>
        </div>
      </section>

      {/* Companion state explorer + Pick your pet */}
      <section className="section companion-section" id="companion" aria-labelledby="companion-title">
        <div className="section-intro">
          <h2 id="companion-title" className="section-title">
            Always know what it&apos;s doing
          </h2>
          <p className="section-sub">
            One glance at your desktop tells you whether Ghost is standing by, working quietly, waiting on your
            approval, or telling you to take a breather. Click any state to see it live.
          </p>
        </div>

        <CompanionStates />

        <div className="pets pets-sub">
          <h3 className="pets-heading">Pick your pet</h3>
          <p className="muted pets-copy">
            Same companion, different face. Choose from six bundled pets, or ask yours to draw a brand new one.
          </p>
          <div className="pets-lineup">
            <img
              src="/screenshots/pets.png"
              width={2304}
              height={476}
              alt="The six pets waving: Ghost the direwolf, Mochi the mint wolf, a hamster, a panda, a bunny and a cat"
              loading="lazy"
            />
            <Link className="pets-dream" href="/docs/pets/" aria-label="Your dream pet — learn how to create a custom pet">
              <svg viewBox="0 0 384 476" width={384} height={476} aria-hidden="true">
                <rect
                  x="56"
                  y="96"
                  width="272"
                  height="284"
                  rx="88"
                  className="pets-dream-frame"
                />
                {/* Cute subtle sparkles */}
                <path
                  d="M308 112 l5 14 l14 5 l-14 5 l-5 14 l-5 -14 l-14 -5 l14 -5 z"
                  className="pets-dream-sparkle"
                />
                <path
                  d="M78 134 l3 9 l9 3 l-9 3 l-3 9 l-3 -9 l-9 -3 l9 -3 z"
                  className="pets-dream-sparkle is-soft"
                />
                <text x="192" y="284" textAnchor="middle" className="pets-dream-q">
                  ?
                </text>
                <text x="192" y="454" textAnchor="middle" className="pets-dream-label">
                  Your dream pet
                </text>
              </svg>
            </Link>
          </div>
        </div>
      </section>

      {/* 8. Clean developer bridge banner */}
      <section className="section dev-banner-section" aria-labelledby="dev-banner-title">
        <div className="dev-banner">
          <div className="dev-banner-copy">
            <span className="dev-banner-tag">For developers</span>
            <h2 id="dev-banner-title">Also run coding agents?</h2>
            <p>
              ironpet watches Cursor, Claude Code, Codex, Gemini CLI, Copilot and Pi in the background, surfaces every
              command approval right beside your pet, catches CI and Sentry alerts, and lets you run parallel pets for
              parallel tasks.
            </p>
          </div>
          <Link className="button" href="/docs/agents/">
            Read the agents guide
          </Link>
        </div>
      </section>

      {/* 9. Straight answers FAQ */}
      {faq.length > 0 && (
        <section className="section faq-section" id="faq" aria-labelledby="faq-title">
          <h2 id="faq-title" className="section-title">
            Straight answers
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
            See all questions
          </Link>
        </section>
      )}

      {/* 10. Final CTA */}
      <section className="section cta" aria-labelledby="cta-title">
        <h2 id="cta-title">Put a personal superhero on your desk.</h2>
        <p className="muted cta-sub">Download for Mac in seconds, open the welcome window, and hand over your first job.</p>
        <DownloadButtons release={release} centered secondary={{ href: "/docs/", label: "Read the docs" }} />
      </section>
    </>
  );
}
