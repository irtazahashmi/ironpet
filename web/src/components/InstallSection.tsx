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
      <div className="install-grid">
        <article className="install-card is-featured">
          <span className="install-tag">Recommended · Apple silicon</span>
          <h3>Download for Mac</h3>
          <p>
            Notarized native macOS app for macOS 14 or later. Drag into Applications, pick what it may do, and click
            Ghost to start.
          </p>
          <div className="install-cta-row">
            <a className="button primary" href={release.dmgUrl}>
              <svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
                <path
                  d="M8 2v8.5M4.5 7 8 10.5 11.5 7M3 13.5h10"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.7"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
              </svg>
              {release.version ? `Download IronPet ${release.version}` : "Download for Mac"}
            </a>
          </div>
          <p className="install-note">Direct DMG · SHA-256 checksums on every GitHub release.</p>
        </article>

        <article className="install-card">
          <span className="install-tag">Apple silicon · Terminal</span>
          <h3>Homebrew</h3>
          <p>Installs the same notarized Mac release and keeps upgrades in your normal brew workflow.</p>
          <div className="install-code-box">
            <pre>
              <code>{site.brew}</code>
            </pre>
            <CopyButton value={site.brew} label="Homebrew command" />
          </div>
          <p className="install-note">
            Remove anytime with <code>brew uninstall --cask ironpet</code>.
          </p>
        </article>

        <article className="install-card">
          <span className="install-tag">Intel or Apple silicon</span>
          <h3>From source</h3>
          <p>Build and install locally on any Mac. Checks dependencies, builds IronPet, and starts it cleanly.</p>
          <div className="install-code-box">
            <pre>
              <code>{sourceCommand}</code>
            </pre>
            <CopyButton value={sourceCommand} label="source install commands" />
          </div>
          <p className="install-note">Requires Xcode command line tools, Bun and npm.</p>
        </article>

        <article className="install-card">
          <span className="install-tag">iOS 17 or later</span>
          <h3>On your iPhone</h3>
          <p>
            Answer approvals, chat, record room meetings, and check Inbox directly over your own Wi-Fi or Tailscale,
            with no relay cloud.
          </p>
          <div className="install-cta-row">
            <AppStoreBadge height={44} />
          </div>
          <p className="install-note">No Mac yet? Tap Try the demo in the app to explore with sample data.</p>
        </article>
      </div>

      <div className="install-footer-links">
        <Link className="text-link" href="/download/">
          All download options &amp; checksums
        </Link>
        <Link className="text-link" href="/docs/getting-started/">
          Two-minute getting started guide
        </Link>
      </div>
    </div>
  );
}
