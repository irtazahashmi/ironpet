"use client";

import Link from "next/link";
import { useRelease } from "@/components/ReleaseProvider";
import type { Release } from "@/lib/release";
import { site } from "@/lib/site";

const tags = ["macos", "swift", "local-first", "open-source", "coding-agents"];
const dirs = ["Sources/IronPetCore", "Sources/IronPet", "iOS/", "Tests/"];

export function RepoProofCard({ release: initialRelease }: { release: Release }) {
  const release = useRelease(initialRelease);
  const showStars = typeof release.stars === "number" && release.stars > 0;

  return (
    <div className="repo-card">
      <div className="repo-card-head">
        <a className="repo-card-name" href={site.repo}>
          <svg width="20" height="20" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M12 .3a12 12 0 0 0-3.8 23.38c.6.12.83-.26.83-.57L9 21.07c-3.34.72-4.04-1.61-4.04-1.61-.55-1.39-1.34-1.76-1.34-1.76-1.08-.74.09-.73.09-.73 1.2.09 1.83 1.24 1.83 1.24 1.08 1.83 2.81 1.3 3.5 1 .1-.78.42-1.31.76-1.61-2.67-.3-5.47-1.33-5.47-5.93 0-1.31.47-2.38 1.24-3.22-.14-.3-.54-1.52.1-3.18 0 0 1-.32 3.3 1.23a11.5 11.5 0 0 1 6 0c2.28-1.55 3.29-1.23 3.29-1.23.64 1.66.24 2.88.12 3.18a4.65 4.65 0 0 1 1.23 3.22c0 4.61-2.8 5.63-5.48 5.92.42.36.81 1.1.81 2.22l-.01 3.29c0 .31.2.69.82.57A12 12 0 0 0 12 .3Z" />
          </svg>
          <span>irtazahashmi/ironpet</span>
        </a>
        <div className="repo-card-badges">
          {showStars && (
            <span className="repo-badge is-stars" aria-label={`${release.stars} GitHub stars`}>
              ★ {release.stars!.toLocaleString("en-US")}
            </span>
          )}
          <span className="repo-badge">MIT</span>
        </div>
      </div>

      <p className="repo-card-desc">
        Native macOS (AppKit + SwiftUI) and iOS companion, Foundation-only core, open evaluation suite, and every
        network call documented in plain English.
      </p>

      <div className="repo-tags" aria-label="Repository topics">
        {tags.map((tag) => (
          <span key={tag}>{tag}</span>
        ))}
      </div>

      <div className="repo-dirs" aria-label="Repository layout">
        {dirs.map((dir) => (
          <code key={dir}>{dir}</code>
        ))}
      </div>

      <div className="repo-links">
        <a className="button" href={site.repo}>
          Browse source on GitHub
        </a>
        <Link className="text-link" href="/docs/benchmarks/">
          Evaluation suite
        </Link>
        <Link className="text-link" href="/docs/privacy/">
          Privacy guide
        </Link>
        <a className="text-link" href={site.security}>
          SECURITY.md
        </a>
      </div>
    </div>
  );
}
