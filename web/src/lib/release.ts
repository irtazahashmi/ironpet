import { cache } from "react";
import {
  RELEASE_API_URL,
  REPO_API_URL,
  fallbackRelease,
  parseGitHubRelease,
  type GitHubReleasePayload,
  type GitHubRepoPayload,
  type Release,
} from "./releaseShared";

export type { Release };

async function fetchRepoStars(): Promise<number | null> {
  try {
    const res = await fetch(REPO_API_URL, {
      headers: { Accept: "application/vnd.github+json" },
    });
    if (!res.ok) return null;
    const repo = (await res.json()) as GitHubRepoPayload;
    return typeof repo.stargazers_count === "number" ? repo.stargazers_count : null;
  } catch {
    return null;
  }
}

/**
 * The latest published release, read once per build (and refreshed in the browser by ReleaseProvider).
 * Falls back to the Releases page when GitHub can't be reached.
 */
export const latestRelease = cache(async (): Promise<Release> => {
  const [releaseRes, stars] = await Promise.all([
    fetch(RELEASE_API_URL, {
      headers: { Accept: "application/vnd.github+json" },
    }).catch(() => null),
    fetchRepoStars(),
  ]);

  if (!releaseRes?.ok) return { ...fallbackRelease, stars };

  try {
    const payload = (await releaseRes.json()) as GitHubReleasePayload;
    return parseGitHubRelease(payload, stars);
  } catch {
    return { ...fallbackRelease, stars };
  }
});
