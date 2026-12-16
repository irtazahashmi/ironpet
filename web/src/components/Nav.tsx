"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { useEffect, useRef, useState } from "react";
import { useRelease } from "@/components/ReleaseProvider";
import type { Release } from "@/lib/release";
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

  const showStars = typeof release.stars === "number" && release.stars >= 25;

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
          <a className="nav-github" href={site.repo} aria-label="ironpet on GitHub">
            <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M12 .3a12 12 0 0 0-3.8 23.38c.6.12.83-.26.83-.57L9 21.07c-3.34.72-4.04-1.61-4.04-1.61-.55-1.39-1.34-1.76-1.34-1.76-1.08-.74.09-.73.09-.73 1.2.09 1.83 1.24 1.83 1.24 1.08 1.83 2.81 1.3 3.5 1 .1-.78.42-1.31.76-1.61-2.67-.3-5.47-1.33-5.47-5.93 0-1.31.47-2.38 1.24-3.22-.14-.3-.54-1.52.1-3.18 0 0 1-.32 3.3 1.23a11.5 11.5 0 0 1 6 0c2.28-1.55 3.29-1.23 3.29-1.23.64 1.66.24 2.88.12 3.18a4.65 4.65 0 0 1 1.23 3.22c0 4.61-2.8 5.63-5.48 5.92.42.36.81 1.1.81 2.22l-.01 3.29c0 .31.2.69.82.57A12 12 0 0 0 12 .3Z" />
            </svg>
            <span>GitHub</span>
            {showStars && <span className="nav-stars">{release.stars!.toLocaleString("en-US")}</span>}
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
                <a href={release.dmgUrl}>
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
