"use client";

import Link from "next/link";
import { useRelease } from "@/components/ReleaseProvider";
import type { Release } from "@/lib/release";
import { site } from "@/lib/site";

export type TrustBenchmark = {
  figure: string;
  label: string;
  detail: string;
};

const topics = ["macos", "swift", "ios", "local-first", "coding-agents", "open-source"];

const repoTree = [
  { kind: "dir" as const, name: "Sources/IronPetCore", note: "Foundation-only core, zero Mac UI imports" },
  { kind: "dir" as const, name: "Sources/IronPet", note: "Native macOS AppKit & SwiftUI app" },
  { kind: "dir" as const, name: "iOS", note: "iPhone companion & Live Activities" },
  { kind: "file" as const, name: "SECURITY.md", note: "Safety rules, privacy & every network call" },
];

const languages = [
  { name: "Swift", pct: 85.4, color: "#f05138" },
  { name: "Rust", pct: 12.0, color: "#dea584" },
  { name: "Python", pct: 0.9, color: "#3572a5" },
  { name: "Other", pct: 1.7, color: "#3178c6" },
];

function GithubMark({ size = 18 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
      <path d="M12 .3a12 12 0 0 0-3.8 23.38c.6.12.83-.26.83-.57L9 21.07c-3.34.72-4.04-1.61-4.04-1.61-.55-1.39-1.34-1.76-1.34-1.76-1.08-.74.09-.73.09-.73 1.2.09 1.83 1.24 1.83 1.24 1.08 1.83 2.81 1.3 3.5 1 .1-.78.42-1.31.76-1.61-2.67-.3-5.47-1.33-5.47-5.93 0-1.31.47-2.38 1.24-3.22-.14-.3-.54-1.52.1-3.18 0 0 1-.32 3.3 1.23a11.5 11.5 0 0 1 6 0c2.28-1.55 3.29-1.23 3.29-1.23.64 1.66.24 2.88.12 3.18a4.65 4.65 0 0 1 1.23 3.22c0 4.61-2.8 5.63-5.48 5.92.42.36.81 1.1.81 2.22l-.01 3.29c0 .31.2.69.82.57A12 12 0 0 0 12 .3Z" />
    </svg>
  );
}

function StarOutlineIcon({ size = 14 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2" />
    </svg>
  );
}

function ArrowUpRightIcon() {
  return (
    <svg width={13} height={13} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={1.8} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M4.5 11.5L11.5 4.5M5.5 4.5h6v6" />
    </svg>
  );
}

export function RepoProofCard({
  release: initialRelease,
  benchmarks = [],
}: {
  release: Release;
  benchmarks?: TrustBenchmark[];
}) {
  const release = useRelease(initialRelease);
  const showStars = typeof release.stars === "number" && release.stars > 0;
  const starText = showStars ? release.stars!.toLocaleString("en-US") : null;

  return (
    <div className="oss-wrap">
      {/* Glacier-mint & frost open-source showcase */}
      <div className="oss-hero">
        <div className="oss-hero-grid">
          <div className="oss-copy">
            <span className="oss-eyebrow">OPEN SOURCE</span>
            <h2 id="open-source-title" className="oss-title">
              Built in the open
            </h2>
            <p className="oss-lede">
              Read every line, inspect every safety rule, and run ironpet completely on your own Mac. No vendor cloud,
              no hidden app analytics, and every network call documented in plain English.
            </p>
            <div className="oss-actions">
              <a
                className="oss-btn is-dark"
                href={site.repo}
                data-track-event="github_click"
                data-track-placement="repo_proof"
              >
                <StarOutlineIcon size={15} />
                <span>Star on GitHub</span>
                {starText && (
                  <>
                    <span className="oss-btn-sep" aria-hidden="true" />
                    <span className="oss-btn-count">{starText}</span>
                  </>
                )}
              </a>
              <a className="oss-btn is-light" href={`${site.repo}/blob/main/CONTRIBUTING.md`}>
                Contribute
              </a>
            </div>
          </div>

          {/* macOS Safari GitHub preview window */}
          <div className="oss-browser" aria-label="GitHub repository preview for irtazahashmi/ironpet">
            <div className="oss-browser-bar">
              <div className="oss-browser-dots" aria-hidden="true">
                <span className="is-red" />
                <span className="is-yellow" />
                <span className="is-green" />
              </div>
              <div className="oss-browser-url">
                <svg width={10} height={10} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                  <path d="M4.5 7V5a3.5 3.5 0 0 1 7 0v2h.5A1.5 1.5 0 0 1 13.5 8.5v5A1.5 1.5 0 0 1 12 15H4a1.5 1.5 0 0 1-1.5-1.5v-5A1.5 1.5 0 0 1 4 7h.5Zm1.5 0h4V5a2 2 0 1 0-4 0v2Z" />
                </svg>
                <span>github.com/irtazahashmi/ironpet</span>
              </div>
              <a className="oss-browser-ext" href={site.repo} aria-label="Open repository on GitHub">
                <ArrowUpRightIcon />
              </a>
            </div>

            <div className="oss-browser-body">
              <div className="oss-repo-head">
                <a className="oss-repo-title" href={site.repo}>
                  <GithubMark size={18} />
                  <span>
                    <span className="oss-repo-owner">irtazahashmi</span>
                    <span className="oss-repo-slash"> / </span>
                    <strong>ironpet</strong>
                  </span>
                  <span className="oss-repo-public">Public</span>
                </a>
                <a className="oss-repo-star" href={site.repo}>
                  <StarOutlineIcon size={12} />
                  <span>Star</span>
                  {starText && <span className="oss-repo-star-n">{starText}</span>}
                </a>
              </div>

              <p className="oss-repo-desc">
                The free, local-first AI desktop pet for macOS and iPhone. Remembers your work, captures meetings, and
                watches coding agents with any model.
              </p>

              <div className="oss-repo-topics" aria-label="Repository topics">
                {topics.map((topic) => (
                  <span key={topic}>{topic}</span>
                ))}
              </div>

              <div className="oss-tree" role="list" aria-label="Repository files">
                <div className="oss-tree-head">
                  <span className="oss-branch-pill">
                    <svg width={11} height={11} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={1.6} aria-hidden="true">
                      <circle cx="4.5" cy="3.5" r="1.8" />
                      <circle cx="11.5" cy="3.5" r="1.8" />
                      <circle cx="4.5" cy="12.5" r="1.8" />
                      <path d="M4.5 5.3v5.4M11.5 5.3c0 2.5-1.5 3.4-7 3.4" />
                    </svg>
                    main
                  </span>
                  <span className="oss-tree-meta">Swift macOS &amp; iOS app, MIT license</span>
                </div>
                {repoTree.map((item) => (
                  <a
                    key={item.name}
                    className="oss-tree-row"
                    href={`${site.repo}/${item.kind === "dir" ? "tree" : "blob"}/main/${item.name}`}
                    role="listitem"
                  >
                    <span className="oss-tree-name">
                      {item.kind === "dir" ? (
                        <svg width={14} height={14} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={1.4} aria-hidden="true">
                          <path d="M1.75 3.5A1.25 1.25 0 0 1 3 2.25h3.1l1.4 1.5H13a1.25 1.25 0 0 1 1.25 1.25v7A1.25 1.25 0 0 1 13 13.25H3a1.25 1.25 0 0 1-1.25-1.25v-8.5Z" />
                        </svg>
                      ) : (
                        <svg width={14} height={14} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={1.4} aria-hidden="true">
                          <path d="M3.5 2.25h6l3 3v8.5h-9v-11.5Z" />
                          <path d="M9.5 2.25v3h3" />
                        </svg>
                      )}
                      <span>{item.name}</span>
                    </span>
                    <span className="oss-tree-note">{item.note}</span>
                  </a>
                ))}
              </div>

              <div className="oss-lang" aria-label="Repository language breakdown">
                <div className="oss-lang-bar">
                  {languages.map((lang) => (
                    <span
                      key={lang.name}
                      style={{ width: `${lang.pct}%`, backgroundColor: lang.color }}
                      title={`${lang.name} ${lang.pct}%`}
                    />
                  ))}
                </div>
                <div className="oss-lang-legend">
                  {languages.map((lang) => (
                    <span key={lang.name} className="oss-lang-item">
                      <span className="oss-lang-dot" style={{ backgroundColor: lang.color }} />
                      <strong>{lang.name}</strong> {lang.pct}%
                    </span>
                  ))}
                </div>
              </div>
            </div>
          </div>
        </div>

        {/* 3 crisp frosted action cards */}
        <div className="oss-cards">
          <a className="oss-card" href={site.repo}>
            <div className="oss-card-top">
              <div className="oss-card-meta">
                <span className="oss-card-icon is-teal" aria-hidden="true">
                  <svg width={16} height={16} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round">
                    <polyline points="16 18 22 12 16 6" />
                    <polyline points="8 6 2 12 8 18" />
                  </svg>
                </span>
                <span className="oss-card-chip">MIT License</span>
              </div>
              <span className="oss-card-arrow" aria-hidden="true">
                <ArrowUpRightIcon />
              </span>
            </div>
            <h3>Read the code</h3>
            <p>Native Swift macOS &amp; iOS app with a Foundation-only core, all on GitHub.</p>
          </a>

          <Link className="oss-card" href="/docs/benchmarks/">
            <div className="oss-card-top">
              <div className="oss-card-meta">
                <span className="oss-card-icon is-blue" aria-hidden="true">
                  <svg width={16} height={16} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round">
                    <path d="M9 3h6M10 3v6.5L5.2 18a2 2 0 0 0 1.7 3h10.2a2 2 0 0 0 1.7-3L14 9.5V3" />
                    <path d="M7.5 15h9" />
                  </svg>
                </span>
                <span className="oss-card-chip">Open Evals</span>
              </div>
              <span className="oss-card-arrow" aria-hidden="true">
                <ArrowUpRightIcon />
              </span>
            </div>
            <h3>Run the benchmarks</h3>
            <p>Every task, memory recall, and safety check is open source and runnable locally.</p>
          </Link>

          <Link className="oss-card" href="/docs/privacy/">
            <div className="oss-card-top">
              <div className="oss-card-meta">
                <span className="oss-card-icon is-indigo" aria-hidden="true">
                  <svg width={16} height={16} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round">
                    <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z" />
                    <path d="M9 12l2 2 4-4" />
                  </svg>
                </span>
                <span className="oss-card-chip">0 Cloud Calls</span>
              </div>
              <span className="oss-card-arrow" aria-hidden="true">
                <ArrowUpRightIcon />
              </span>
            </div>
            <h3>Zero-cloud privacy</h3>
            <p>Inspect every outbound network call in our privacy guide and SECURITY.md.</p>
          </Link>
        </div>
      </div>

      {/* Measured Trust Benchmarks bar */}
      {benchmarks.length > 0 && (
        <div className="oss-benchmarks">
          <div className="oss-benchmarks-head">
            <span className="oss-benchmarks-kicker">Measured in our open evaluation suite</span>
            <div className="oss-benchmarks-links">
              <Link href="/docs/benchmarks/">Full report</Link>
              <a href={site.security}>SECURITY.md</a>
            </div>
          </div>
          <div className="oss-benchmarks-grid">
            {benchmarks.map((item) => (
              <div key={item.label} className="oss-stat">
                <span className="oss-stat-figure">{item.figure}</span>
                <span className="oss-stat-label">{item.label}</span>
                <p className="oss-stat-detail">{item.detail}</p>
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}
