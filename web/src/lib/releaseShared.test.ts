import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { fallbackRelease, parseGitHubRelease } from "./releaseShared.ts";

const base = "https://github.com/irtazahashmi/ironpet/releases/download/v1.2.3/";
const asset = (name: string) => ({ name, browser_download_url: `${base}${name}` });
const swiftDmg = asset("IronPet-1.2.3.dmg");
const desktopDmg = asset("IronPet-Desktop-1.2.3-macos-arm64.dmg");
const desktopUnsigned = asset("IronPet-Desktop-1.2.3-macos-arm64-unsigned.dmg");
const payload = (assets: ReturnType<typeof asset>[]) => ({
  tag_name: "v1.2.3",
  html_url: "https://github.com/irtazahashmi/ironpet/releases/tag/v1.2.3",
  assets,
});

describe("parseGitHubRelease", () => {
  it("links the Mac app's DMG when the desktop DMG comes first", () => {
    assert.equal(parseGitHubRelease(payload([desktopDmg, desktopUnsigned, swiftDmg]), null).dmgUrl, swiftDmg.browser_download_url);
  });

  it("links the Mac app's DMG when the desktop DMG comes last", () => {
    assert.equal(parseGitHubRelease(payload([swiftDmg, desktopDmg, desktopUnsigned]), null).dmgUrl, swiftDmg.browser_download_url);
  });

  it("links the Mac app's unsigned DMG before any desktop DMG", () => {
    const unsigned = asset("IronPet-1.2.3-unsigned.dmg");
    assert.equal(parseGitHubRelease(payload([desktopDmg, unsigned]), null).dmgUrl, unsigned.browser_download_url);
  });

  it("falls back to the release page when only a desktop DMG exists", () => {
    const release = parseGitHubRelease(payload([desktopDmg]), null);
    assert.equal(release.dmgUrl, "https://github.com/irtazahashmi/ironpet/releases/tag/v1.2.3");
    assert.equal(release.version, "1.2.3");
  });

  it("keeps the fallback link when the release has no assets", () => {
    assert.equal(parseGitHubRelease({}, null).dmgUrl, fallbackRelease.notesUrl);
  });
});
