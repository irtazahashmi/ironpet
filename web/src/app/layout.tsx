import type { Metadata, Viewport } from "next";
import type { ReactNode } from "react";
import { Footer } from "@/components/Footer";
import { Nav } from "@/components/Nav";
import { ReleaseProvider } from "@/components/ReleaseProvider";
import { latestRelease } from "@/lib/release";
import { site } from "@/lib/site";
import "./globals.css";

export const metadata: Metadata = {
  metadataBase: new URL(site.url),
  title: { default: "ironpet · Your personal AI superhero", template: "%s · ironpet" },
  description:
    "The free, open-source AI superhero that remembers your work, captures your meetings, runs quiet background checks, and watches your coding agents. All locally on your Mac, always asking first.",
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
          <Nav release={release} />
          <main id="main">{children}</main>
          <Footer release={release} />
        </ReleaseProvider>
      </body>
    </html>
  );
}
