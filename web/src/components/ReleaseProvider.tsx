"use client";

import { createContext, useContext, useEffect, useState, type ReactNode } from "react";
import { trackEvent } from "@/lib/analytics";
import {
  RELEASE_API_URL,
  REPO_API_URL,
  parseGitHubRelease,
  type GitHubReleasePayload,
  type GitHubRepoPayload,
  type Release,
} from "@/lib/releaseShared";

const STORAGE_KEY = "ironpet:latest-release:v1";
const CACHE_TTL_MS = 10 * 60 * 1000;

type CachedEntry = {
  fetchedAt: number;
  release: Release;
};

const ReleaseContext = createContext<Release | null>(null);

function readCachedRelease(): Release | null {
  try {
    const raw = sessionStorage.getItem(STORAGE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as CachedEntry;
    if (typeof parsed?.fetchedAt !== "number" || !parsed.release) return null;
    if (Date.now() - parsed.fetchedAt > CACHE_TTL_MS) return null;
    return parsed.release;
  } catch {
    return null;
  }
}

function writeCachedRelease(release: Release) {
  try {
    const entry: CachedEntry = { fetchedAt: Date.now(), release };
    sessionStorage.setItem(STORAGE_KEY, JSON.stringify(entry));
  } catch {
    // Ignore storage errors (private mode / disabled storage).
  }
}

export function ReleaseProvider({ initial, children }: { initial: Release; children: ReactNode }) {
  const [release, setRelease] = useState<Release>(initial);

  useEffect(() => {
    const cached = readCachedRelease();
    if (cached) {
      setRelease(cached);
      return;
    }

    const controller = new AbortController();

    async function refresh() {
      try {
        const [releaseRes, repoRes] = await Promise.all([
          fetch(RELEASE_API_URL, {
            headers: { Accept: "application/vnd.github+json" },
            signal: controller.signal,
          }).catch(() => null),
          fetch(REPO_API_URL, {
            headers: { Accept: "application/vnd.github+json" },
            signal: controller.signal,
          }).catch(() => null),
        ]);

        let stars = initial.stars;
        if (repoRes?.ok) {
          const repo = (await repoRes.json()) as GitHubRepoPayload;
          if (typeof repo.stargazers_count === "number") {
            stars = repo.stargazers_count;
          }
        }

        if (!releaseRes?.ok) {
          if (stars !== initial.stars && !controller.signal.aborted) {
            const updated = { ...initial, stars };
            setRelease(updated);
            writeCachedRelease(updated);
          }
          return;
        }

        const payload = (await releaseRes.json()) as GitHubReleasePayload;
        const fresh = parseGitHubRelease(payload, stars);
        if (!controller.signal.aborted) {
          setRelease(fresh);
          writeCachedRelease(fresh);
        }
      } catch {
        // Keep the build-time snapshot if offline or rate-limited.
      }
    }

    void refresh();
    return () => controller.abort();
  }, [initial]);

  return <ReleaseContext.Provider value={release}>{children}</ReleaseContext.Provider>;
}

export function useRelease(fallback: Release): Release {
  return useContext(ReleaseContext) ?? fallback;
}

export function ReleaseDownloadButton({ initial }: { initial: Release }) {
  const release = useRelease(initial);
  return (
    <a
      className="button primary"
      href={release.dmgUrl}
      onClick={() => trackEvent("download_click", { placement: "download_page", version: release.version ?? undefined })}
    >
      {release.version ? `Download IronPet ${release.version}` : "Download the latest DMG"}
    </a>
  );
}

export function ReleaseNotesLink({ initial, label }: { initial: Release; label: string }) {
  const release = useRelease(initial);
  return (
    <a
      href={release.notesUrl}
      onClick={() => trackEvent("outbound_click", { placement: "download_page", label: "release_notes" })}
    >
      {label}
    </a>
  );
}
