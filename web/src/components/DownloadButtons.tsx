"use client";

import Link from "next/link";
import { useRelease } from "@/components/ReleaseProvider";
import { trackEvent } from "@/lib/analytics";
import type { Release } from "@/lib/release";
import { site } from "@/lib/site";

type SecondaryCta = { href: string; label: string; external?: boolean };

const defaultSecondary: SecondaryCta = { href: site.repo, label: "View on GitHub", external: true };

export function DownloadButtons({
  release: initialRelease,
  centered = false,
  secondary = defaultSecondary,
  showBrew = false,
}: {
  release: Release;
  centered?: boolean;
  secondary?: SecondaryCta;
  showBrew?: boolean;
}) {
  const release = useRelease(initialRelease);
  return (
    <div className={`download${centered ? " is-centered" : ""}`}>
      <div className="download-buttons">
        <a
          className="button primary"
          href={release.dmgUrl}
          onClick={() => trackEvent("download_click", { placement: "hero", version: release.version ?? undefined })}
        >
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
          Download for Mac
        </a>
        {secondary.external ? (
          <a
            className="button"
            href={secondary.href}
            onClick={() =>
              trackEvent(secondary.href.includes("github.com") ? "github_click" : "outbound_click", {
                placement: "hero",
                label: secondary.label,
              })
            }
          >
            {secondary.label}
          </a>
        ) : (
          <Link className="button" href={secondary.href}>
            {secondary.label}
          </Link>
        )}
      </div>
      {showBrew && (
        <p className="brew-line">
          <span>or</span> <code>{site.brew}</code>
        </p>
      )}
      <p className="download-note">
        Free · MIT open source · <Link href="/download/">All install options</Link>
      </p>
    </div>
  );
}
