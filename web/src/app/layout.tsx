import type { Metadata, Viewport } from "next";
import type { ReactNode } from "react";
import { AnalyticsTracker } from "@/components/AnalyticsTracker";
import { Footer } from "@/components/Footer";
import { Nav } from "@/components/Nav";
import { ReleaseProvider } from "@/components/ReleaseProvider";
import { latestRelease } from "@/lib/release";
import { site } from "@/lib/site";
import "./globals.css";

export const metadata: Metadata = {
  metadataBase: new URL(site.url),
  title: { default: "ironpet · Run your coding agents from Mac, iPhone, and Watch", template: "%s · ironpet" },
  description:
    "Free, open-source companion for Claude Code, Cursor, Codex, and Gemini CLI. Watch every session, approve edits and commands from your Mac, iPhone, or Apple Watch, and keep local memory, voice, and meeting notes on your device.",
  icons: { icon: "/icon.png", apple: "/icon.png" },
  openGraph: { siteName: "ironpet", type: "website" },
};

export const viewport: Viewport = {
  themeColor: "#faf9f7",
};

export default async function RootLayout({ children }: { children: ReactNode }) {
  const release = await latestRelease();
  return (
    <html lang="en">
      <body>
        <a className="skip" href="#main">
          Skip to content
        </a>
        <ReleaseProvider initial={release}>
          <AnalyticsTracker />
          <Nav release={release} />
          <main id="main">{children}</main>
          <Footer release={release} />
        </ReleaseProvider>
      </body>
    </html>
  );
}
