import Link from "next/link";
import { AppStoreBadge } from "@/components/AppStoreBadge";
import { CompanionStates } from "@/components/CompanionStates";
import { ComparisonSection } from "@/components/ComparisonSection";
import { DownloadButtons } from "@/components/DownloadButtons";
import { GhostDemo } from "@/components/ghost/GhostDemo";
import { HeroIntroVideo } from "@/components/HeroIntroVideo";
import { HowItWorks } from "@/components/HowItWorks";
import { InstallSection } from "@/components/InstallSection";
import { RepoProofCard } from "@/components/RepoProofCard";
import { UseCaseShowcase } from "@/components/UseCaseShowcase";
import { WorksWithStrip } from "@/components/WorksWithStrip";
import { formatPercent, getBenchmarks, poisonedMemoryCount } from "@/lib/benchmarks";
import { getFaq } from "@/lib/content";
import { latestRelease } from "@/lib/release";
import { site } from "@/lib/site";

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
          <div className="hero-title-row">
            <h1>Your personal AI superhero.</h1>
            <div id="hero-pet-anchor" className="hero-pet-anchor" aria-hidden="true" />
          </div>
          <p className="lede">
            The free, open-source AI superhero that remembers your work, captures your meetings, runs quiet background
            checks, and watches your coding agents. All locally on your Mac, always asking first.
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

      {/* 2. Works-with strip */}
      <WorksWithStrip />

      {/* 3. How it works */}
      <section className="section how-section" id="how" aria-labelledby="how-title">
        <div className="how-intro">
          <p className="how-kicker">How it works</p>
          <h2 id="how-title" className="how-heading">
            From a question to done,
            <br />
            in five steps
          </h2>
          <p className="how-sub">
            You talk or type. ironpet sees what you share, remembers your work, acts across your apps, and asks before
            anything you can&apos;t undo.
          </p>
          <a className="how-cta" href={site.repo} target="_blank" rel="noreferrer">
            <svg viewBox="0 0 16 16" width={16} height={16} fill="currentColor" aria-hidden="true">
              <path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27s1.36.09 2 .27c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.01 8.01 0 0 0 16 8c0-4.42-3.58-8-8-8Z" />
            </svg>
            <span>Get it on GitHub</span>
          </a>
        </div>
        <HowItWorks />
      </section>

      {/* 4. What you can hand over: interactive showcase */}
      <section className="section" id="use-cases" aria-labelledby="use-cases-title">
        <div className="section-intro">
          <h2 id="use-cases-title" className="section-title">
            What you can hand over
          </h2>
          <p className="section-sub">
            From call briefs, meeting notes and screen help to background watchers, mini dashboards and coding agents.
            Click any job to see it in action.
          </p>
        </div>
        <UseCaseShowcase />
      </section>

      {/* 5. Companion state explorer + Pick your pet */}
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
            <Link className="pets-dream" href="/docs/pets/" aria-label="Your dream pet: learn how to create a custom pet">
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

      {/* 6. iPhone app */}
      <section className="section" id="iphone" aria-labelledby="iphone-title">
        <div className="iphone-banner">
          <div className="iphone-copy">
            <span className="dev-banner-tag">New on the App Store</span>
            <h2 id="iphone-title">Your companion, now in your pocket</h2>
            <p className="iphone-lede">
              The ironpet iPhone app keeps you connected to your pet when you step away from your desk. It talks only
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

      {/* 7. Why ironpet? Comparison */}
      <section className="section" id="compare" aria-labelledby="compare-title">
        <div className="section-intro">
          <h2 id="compare-title" className="section-title">
            Why ironpet?
          </h2>
          <p className="section-sub">
            A calm, honest look at how a local MIT companion compares with cloud AI assistants and separate tools.
          </p>
        </div>
        <ComparisonSection />
      </section>

      {/* 8. Built in the open + Measured Trust Benchmarks */}
      <section className="section" id="open-source" aria-labelledby="open-source-title">
        <div className="section-intro">
          <h2 id="open-source-title" className="section-title">
            Built in the open
          </h2>
          <p className="section-sub">
            Zero cloud servers, zero analytics, and an open-source evaluation suite you can inspect and run yourself.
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

        <RepoProofCard release={release} />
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

      {/* 10. Inline Install */}
      <section className="section install-section" id="install" aria-labelledby="install-title">
        <div className="section-intro">
          <h2 id="install-title" className="section-title">
            Get ironpet on your Mac
          </h2>
          <p className="section-sub">
            Download the notarized Mac app, install with Homebrew, build from source, or grab the iPhone companion.
          </p>
        </div>
        <InstallSection release={release} />
      </section>
    </>
  );
}
