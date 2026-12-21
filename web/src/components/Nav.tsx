"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { useEffect, useRef, useState } from "react";
import { useRelease } from "@/components/ReleaseProvider";
import { trackEvent } from "@/lib/analytics";
import type { Release } from "@/lib/release";
import { formatStarCount } from "@/lib/releaseShared";
import { site } from "@/lib/site";

const sectionLinks = [
  { href: "/#how", label: "How it works" },
  { href: "/#use-cases", label: "Use cases" },
  { href: "/#iphone", label: "iPhone" },
  { href: "/#compare", label: "Compare" },
  { href: "/#faq", label: "FAQ" },
];

export function Nav({ release: initialRelease }: { release: Release }) {
  const release = useRelease(initialRelease);
  const pathname = usePathname();
  const [downloadOpen, setDownloadOpen] = useState(false);
  const [mobileOpen, setMobileOpen] = useState(false);
  const downloadRef = useRef<HTMLDivElement>(null);
  const mobileRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    setDownloadOpen(false);
    setMobileOpen(false);
  }, [pathname]);

  useEffect(() => {
    if (!downloadOpen && !mobileOpen) return;
    const onDown = (e: MouseEvent) => {
      const target = e.target as Node;
      if (downloadOpen && !downloadRef.current?.contains(target)) setDownloadOpen(false);
      if (mobileOpen && !mobileRef.current?.contains(target)) setMobileOpen(false);
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setDownloadOpen(false);
        setMobileOpen(false);
      }
    };
    document.addEventListener("mousedown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("mousedown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [downloadOpen, mobileOpen]);

  const showStars = typeof release.stars === "number" && release.stars > 0;
  const starCount = showStars ? formatStarCount(release.stars!) : null;
  const starAriaLabel = showStars
    ? `Star ironpet on GitHub (${release.stars!.toLocaleString("en-US")} stars)`
    : "Star ironpet on GitHub";

  return (
    <header className="nav">
      <div className="nav-inner">
        <Link href="/" className="wordmark" aria-label="ironpet home">
          <img src="/icon.png" alt="" width={38} height={38} />
          <span>ironpet</span>
        </Link>

        <nav className="nav-anchors" aria-label="Sections">
          {sectionLinks.map((item) => (
            <Link key={item.href} href={item.href}>
              {item.label}
            </Link>
          ))}
        </nav>

        <nav className="nav-links" aria-label="Main">
          <Link href="/docs/" aria-current={pathname.startsWith("/docs") ? "page" : undefined}>
            Docs
          </Link>
          <a
            className="nav-github"
            href={site.repo}
            target="_blank"
            rel="noopener noreferrer"
            aria-label={starAriaLabel}
            title="Star ironpet on GitHub"
            onClick={() => trackEvent("github_click", { placement: "nav_star" })}
          >
            <svg
              className="nav-star-icon"
              width="15"
              height="15"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.9"
              strokeLinecap="round"
              strokeLinejoin="round"
              aria-hidden="true"
            >
              <polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2" />
            </svg>
            <span className="nav-star-label">Star</span>
            {starCount && (
              <>
                <span className="nav-star-sep" aria-hidden="true" />
                <span className="nav-stars">{starCount}</span>
              </>
            )}
          </a>

          <div className="nav-menu" ref={downloadRef}>
            <button
              type="button"
              className="nav-download"
              aria-expanded={downloadOpen}
              aria-haspopup="true"
              onClick={() => {
                setMobileOpen(false);
                setDownloadOpen((v) => !v);
              }}
            >
              Download
              <svg width="11" height="11" viewBox="0 0 12 12" aria-hidden="true">
                <path
                  d="M2.5 4.5 6 8l3.5-3.5"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.8"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
              </svg>
            </button>
            {downloadOpen && (
              <div className="nav-dropdown">
                <a
                  href={release.dmgUrl}
                  onClick={() => {
                    trackEvent("download_click", { placement: "nav_dropdown", version: release.version ?? undefined });
                    setDownloadOpen(false);
                  }}
                >
                  <strong>Mac (Apple silicon)</strong>
                  <span>{release.version ? `IronPet ${release.version} · Direct DMG` : "Latest DMG"}</span>
                </a>
                <Link href="/download/#homebrew" onClick={() => setDownloadOpen(false)}>
                  <strong>Homebrew</strong>
                  <span>brew install --cask</span>
                </Link>
                <Link href="/download/#source" onClick={() => setDownloadOpen(false)}>
                  <strong>Mac (Intel) or from source</strong>
                  <span>Build locally with install.sh</span>
                </Link>
              </div>
            )}
          </div>

          <div className="nav-mobile-menu" ref={mobileRef}>
            <button
              type="button"
              className="nav-mobile-toggle"
              aria-label="Open section links"
              aria-expanded={mobileOpen}
              aria-haspopup="true"
              onClick={() => {
                setDownloadOpen(false);
                setMobileOpen((v) => !v);
              }}
            >
              <svg width="18" height="18" viewBox="0 0 18 18" aria-hidden="true">
                {mobileOpen ? (
                  <path
                    d="M4.5 4.5 13.5 13.5M13.5 4.5 4.5 13.5"
                    fill="none"
                    stroke="currentColor"
                    strokeWidth="1.8"
                    strokeLinecap="round"
                  />
                ) : (
                  <path
                    d="M3 5h12M3 9h12M3 13h12"
                    fill="none"
                    stroke="currentColor"
                    strokeWidth="1.8"
                    strokeLinecap="round"
                  />
                )}
              </svg>
            </button>
            {mobileOpen && (
              <div className="nav-dropdown nav-mobile-dropdown">
                {sectionLinks.map((item) => (
                  <Link key={item.href} href={item.href} onClick={() => setMobileOpen(false)}>
                    <strong>{item.label}</strong>
                  </Link>
                ))}
                <Link href="/docs/" onClick={() => setMobileOpen(false)}>
                  <strong>Docs</strong>
                </Link>
              </div>
            )}
          </div>
        </nav>
      </div>
    </header>
  );
}
