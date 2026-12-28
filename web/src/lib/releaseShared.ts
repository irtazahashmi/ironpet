import { site } from "./site.ts";

export type Release = {
  version: string | null;
  dmgUrl: string;
  notesUrl: string;
  stars: number | null;
};

export const RELEASE_API_URL = "https://api.github.com/repos/irtazahashmi/ironpet/releases/latest";
export const REPO_API_URL = "https://api.github.com/repos/irtazahashmi/ironpet";
const DESKTOP_APP_PREFIX = "IronPet-Desktop-";
const ALLOWED_GITHUB_PREFIX = "https://github.com/irtazahashmi/ironpet/";

export const fallbackRelease: Release = {
  version: null,
  dmgUrl: `${site.releases}/latest`,
  notesUrl: `${site.releases}/latest`,
  stars: null,
};

export type GitHubReleasePayload = {
  tag_name?: string;
  html_url?: string;
  assets?: { name?: string; browser_download_url?: string }[];
};

export type GitHubRepoPayload = {
  stargazers_count?: number;
};

function safeGitHubUrl(url: string | undefined, fallbackUrl: string): string {
  return typeof url === "string" && url.startsWith(ALLOWED_GITHUB_PREFIX) ? url : fallbackUrl;
}

export function formatStarCount(count: number): string {
  if (count < 1000) return String(count);
  if (count < 10_000) {
    const rounded = Math.round(count / 100) / 10;
    return rounded >= 10 ? `${Math.round(rounded)}k` : `${Number.isInteger(rounded) ? rounded : rounded.toFixed(1)}k`;
  }
  if (count < 1_000_000) return `${Math.round(count / 1000)}k`;
  const millions = Math.round(count / 100_000) / 10;
  return `${Number.isInteger(millions) ? millions : millions.toFixed(1)}m`;
}

export function parseGitHubRelease(payload: GitHubReleasePayload, stars: number | null): Release {
  const assets = Array.isArray(payload.assets) ? payload.assets : [];
  // The release also holds the desktop app's DMG (IronPet-Desktop-<version>-macos-arm64.dmg). The download button is the Mac app.
  const dmgs = assets.filter((a) => typeof a.name === "string" && a.name.endsWith(".dmg") && !a.name.startsWith(DESKTOP_APP_PREFIX));
  const dmg = dmgs.find((a) => !a.name?.includes("unsigned")) ?? dmgs[0];
  const notesUrl = safeGitHubUrl(payload.html_url, fallbackRelease.notesUrl);
  const dmgUrl = safeGitHubUrl(dmg?.browser_download_url, notesUrl);
  const version = typeof payload.tag_name === "string" ? payload.tag_name.replace(/^v/, "") : null;

  return { version, dmgUrl, notesUrl, stars };
}
