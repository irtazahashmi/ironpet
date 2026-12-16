"use client";

import Link from "next/link";
import { useEffect, useRef, useState } from "react";
import { AppStoreBadge } from "@/components/AppStoreBadge";
import { useRelease } from "@/components/ReleaseProvider";
import type { Release } from "@/lib/release";
import { site } from "@/lib/site";

const sourceCommand = `git clone ${site.repo}.git\ncd ironpet\n./scripts/install.sh`;

function CopyButton({ value, label }: { value: string; label: string }) {
  const [copied, setCopied] = useState(false);
  const timerRef = useRef<ReturnType<typeof setTimeout>>(undefined);

  useEffect(() => {
    return () => clearTimeout(timerRef.current);
  }, []);

  async function handleCopy() {
    try {
      await navigator.clipboard.writeText(value);
      setCopied(true);
      clearTimeout(timerRef.current);
      timerRef.current = setTimeout(() => setCopied(false), 2000);
    } catch {
      // Fallback: ignore if clipboard access is unavailable.
    }
  }

  return (
    <>
      <button
        type="button"
        className={`install-copy${copied ? " is-copied" : ""}`}
        onClick={handleCopy}
        aria-label={copied ? `${label} copied` : `Copy ${label}`}
      >
        {copied ? (
          <>
            <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden="true">
              <path d="M3 8.5 6.5 12 13 4.5" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
            <span>Copied</span>
          </>
        ) : (
          <>
            <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
              <rect x="5.5" y="5.5" width="8" height="8" rx="1.5" />
              <path d="M10.5 5.5V3.75A1.25 1.25 0 0 0 9.25 2.5h-5.5A1.25 1.25 0 0 0 2.5 3.75v5.5A1.25 1.25 0 0 0 3.75 10.5H5.5" />
            </svg>
            <span>Copy</span>
          </>
        )}
      </button>
      <span className="sr-only" role="status" aria-live="polite">
        {copied ? `${label} copied to clipboard.` : ""}
      </span>
    </>
  );
}

export function InstallSection({ release: initialRelease }: { release: Release }) {
  const release = useRelease(initialRelease);

  return (
    <div className="install-wrap">
      {/* Row 1: Asymmetric hero Mac card + iPhone companion card */}
      <div className="install-top-grid">
        <article className="install-card is-mac">
          <div className="install-card-head">
            <div className="install-app-badge">
              <img src="/icon.png" alt="" width={46} height={46} />
              <div>
                <span className="install-pill is-mint">Recommended · Apple Silicon</span>
                <h3>Download for Mac</h3>
              </div>
            </div>
            {release.version && <span className="install-version-chip">v{release.version}</span>}
          </div>

          <p className="install-card-desc">
            Notarized native macOS app for macOS 14 or later. Drag into Applications, pick what it may do, and click
            Ghost to start.
          </p>

          <div className="install-cta-row">
            <a className="install-primary-btn" href={release.dmgUrl}>
              <svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
                <path
                  d="M8 2v8.5M4.5 7 8 10.5 11.5 7M3 13.5h10"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.8"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
              </svg>
              <span>{release.version ? `Download IronPet ${release.version}` : "Download for Mac"}</span>
            </a>
            <span className="install-free-badge">Free · MIT</span>
          </div>

          <ul className="install-specs" aria-label="Mac download details">
            <li>Notarized by Apple</li>
            <li>Direct DMG</li>
            <li>SHA-256 verified</li>
          </ul>
        </article>

        <article className="install-card is-ios">
          <div className="install-card-head">
            <span className="install-icon-chip is-indigo" aria-hidden="true">
              <svg width={18} height={18} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round">
                <rect x="6" y="2" width="12" height="20" rx="3" />
                <path d="M11 18h2" />
              </svg>
            </span>
            <span className="install-pill is-indigo">iOS 17 or later</span>
          </div>

          <h3>On your iPhone</h3>
          <p className="install-card-desc">
            Answer approvals, chat, record room meetings, and check Inbox directly over your own Wi-Fi or Tailscale,
            with no relay cloud.
          </p>

          <div className="install-cta-row">
            <AppStoreBadge height={44} />
          </div>

          <p className="install-note">No Mac yet? Tap Try the demo in the app to explore with sample data.</p>
        </article>
      </div>

      {/* Row 2: Clean terminal install cards (zero Copy-button overlap) */}
      <div className="install-dev-grid">
        <article className="install-card is-dev">
          <div className="install-card-head">
            <div className="install-dev-title">
              <span className="install-icon-chip is-teal" aria-hidden="true">
                <svg width={16} height={16} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round">
                  <polyline points="4 17 10 11 4 5" />
                  <line x1="12" y1="19" x2="20" y2="19" />
                </svg>
              </span>
              <h3>Homebrew</h3>
            </div>
            <span className="install-pill is-neutral">Apple Silicon · Terminal</span>
          </div>

          <p className="install-card-desc">
            Installs the same notarized Mac release and keeps upgrades inside your normal brew workflow.
          </p>

          <div className="install-terminal">
            <div className="install-terminal-bar">
              <div className="install-terminal-dots" aria-hidden="true">
                <span />
                <span />
                <span />
              </div>
              <span className="install-terminal-label">zsh · Homebrew</span>
              <CopyButton value={site.brew} label="Homebrew command" />
            </div>
            <pre>
              <code>
                <span className="install-prompt" aria-hidden="true">$ </span>
                {site.brew}
              </code>
            </pre>
          </div>

          <p className="install-note">
            Remove anytime with <code>brew uninstall --cask ironpet</code>.
          </p>
        </article>

        <article className="install-card is-dev">
          <div className="install-card-head">
            <div className="install-dev-title">
              <span className="install-icon-chip is-blue" aria-hidden="true">
                <svg width={16} height={16} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round">
                  <path d="M16 18l6-6-6-6M8 6l-6 6 6 6" />
                </svg>
              </span>
              <h3>From source</h3>
            </div>
            <span className="install-pill is-neutral">Intel or Apple Silicon</span>
          </div>

          <p className="install-card-desc">
            Build and install locally on any Mac. Checks dependencies, builds IronPet, and launches it cleanly.
          </p>

          <div className="install-terminal">
            <div className="install-terminal-bar">
              <div className="install-terminal-dots" aria-hidden="true">
                <span />
                <span />
                <span />
              </div>
              <span className="install-terminal-label">zsh · Build locally</span>
              <CopyButton value={sourceCommand} label="source install commands" />
            </div>
            <pre>
              <code>{sourceCommand}</code>
            </pre>
          </div>

          <p className="install-note">Requires Xcode command line tools, Bun, and npm.</p>
        </article>
      </div>

      <div className="install-footer-links">
        <Link className="install-footer-pill" href="/download/">
          <span>All download options &amp; checksums</span>
          <span aria-hidden="true">→</span>
        </Link>
        <Link className="install-footer-pill" href="/docs/getting-started/">
          <span>Two-minute getting started guide</span>
          <span aria-hidden="true">→</span>
        </Link>
      </div>
    </div>
  );
}
