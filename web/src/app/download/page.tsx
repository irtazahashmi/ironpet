import type { Metadata } from "next";
import Link from "next/link";
import { AppStoreBadge } from "@/components/AppStoreBadge";
import { ReleaseDownloadButton, ReleaseNotesLink } from "@/components/ReleaseProvider";
import { latestRelease } from "@/lib/release";
import { site } from "@/lib/site";

export const metadata: Metadata = {
  title: "Download",
  description:
    "Download ironpet for macOS: a DMG for Apple silicon, Homebrew, or build it from source on any Mac. Get the iPhone app on the App Store.",
};

const afterDownload = [
  {
    num: "1",
    title: "Drag to Applications",
    body: "Open the DMG and drag IronPet into your Applications folder like any Mac app.",
  },
  {
    num: "2",
    title: "Pick what it may do",
    body: "The welcome window lets you turn features on or off. Nothing changes until you press Start.",
  },
  {
    num: "3",
    title: "Click your pet to start",
    body: "Chat, ask about your screen, or tell it something to remember. You can hide developer tabs anytime.",
  },
];

export default async function DownloadPage() {
  const release = await latestRelease();
  return (
    <div className="page">
      <header className="page-head">
        <h1>Download ironpet</h1>
        <p>
          Free and open source for macOS 14 or later. Connects to an AI tool you already have signed in on your Mac
          (such as Claude Code, Cursor, Codex or Gemini CLI), with no extra account or subscription.
        </p>
      </header>

      <div className="download-options">
        <section className="option option-featured" id="dmg">
          <span className="option-tag">Recommended · Mac with Apple silicon</span>
          <h2>Download the Mac app</h2>
          <p>
            Ready-to-run native macOS app. Keeps itself up to date quietly when you're not mid-conversation (or turn
            auto-updates off anytime in Settings).
          </p>
          <ReleaseDownloadButton initial={release} />
          <ol className="download-steps">
            {afterDownload.map((step) => (
              <li key={step.num}>
                <span className="download-step-num">{step.num}</span>
                <div>
                  <strong>{step.title}</strong>
                  <p>{step.body}</p>
                </div>
              </li>
            ))}
          </ol>
          <p className="download-note">
            Need to verify the download? Every release includes a <code>.sha256</code> file on the{" "}
            <ReleaseNotesLink initial={release} label="GitHub release page" />.
          </p>
        </section>

        <h2 className="download-subhead">Other ways to install</h2>

        <section className="option" id="homebrew">
          <span className="option-tag">Mac with Apple silicon</span>
          <h2>Install with Homebrew</h2>
          <p>Installs the same notarized release from your terminal.</p>
          <pre>
            <code>{site.brew}</code>
          </pre>
          <p className="download-note">
            Uninstall anytime with <code>brew uninstall --cask ironpet</code> (add <code>--zap</code> to clear preferences
            too).
          </p>
        </section>

        <section className="option" id="source">
          <span className="option-tag">Mac with Intel, or any Mac</span>
          <h2>Build from source</h2>
          <p>
            Needs Xcode command line tools, <a href="https://bun.sh">Bun</a> and npm. The script checks for anything
            missing, builds IronPet, installs it and starts it.
          </p>
          <pre>
            <code>{`git clone ${site.repo}.git\ncd ironpet\n./scripts/install.sh`}</code>
          </pre>
        </section>

        <h2 className="download-subhead">On your iPhone</h2>

        <section className="option" id="iphone">
          <span className="option-tag">iOS 17 or later</span>
          <h2>Get the iPhone app</h2>
          <p>
            Approve agent commands, chat with your pet, use voice mode and clear your Inbox away from your desk. It pairs
            with ironpet on your Mac and talks only to it, over your Wi-Fi or Tailscale.
          </p>
          <AppStoreBadge placement="download_page" />
          <p className="download-note">
            Pair it in <strong>Settings → Devices</strong> on your Mac. See <Link href="/docs/iphone/">iPhone</Link>.
          </p>
        </section>
      </div>

      <p className="muted" style={{ marginTop: 32 }}>
        First time? <Link href="/docs/getting-started/">Getting started</Link> walks through setup and permissions in
        two minutes.
      </p>
    </div>
  );
}
