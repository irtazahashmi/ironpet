import type { Metadata } from "next";
import Link from "next/link";
import { docSections, getDocs } from "@/lib/content";

export const metadata: Metadata = {
  title: "Docs",
  description: "How to install ironpet in two minutes and use everything your personal assistant can do.",
};

const quickStarts = [
  {
    step: "Step 1",
    title: "Install in 2 minutes",
    body: "Download the Mac app, pick what your pet may do in the welcome window, and say hi.",
    href: "/docs/getting-started/",
  },
  {
    step: "Step 2",
    title: "Your first 5 minutes",
    body: "Everyday shortcuts, asking about your screen, customising the sidebar, and Welcome back.",
    href: "/docs/using-ironpet/",
  },
  {
    step: "Trust",
    title: "What stays on your Mac",
    body: "Everything stored locally, what stays off by default, and every network request ironpet can make.",
    href: "/docs/privacy/",
  },
];

export default function DocsIndex() {
  const docs = getDocs();
  return (
    <div className="page">
      <header className="page-head">
        <h1>ironpet docs</h1>
        <p>Everything your assistant can do, in plain English. New here? Start with the three guides below.</p>
      </header>

      <section className="docs-start" aria-label="Start here">
        {quickStarts.map((item) => (
          <Link key={item.href} href={item.href} className="docs-start-card">
            <span className="docs-start-step">{item.step}</span>
            <h2>{item.title}</h2>
            <p>{item.body}</p>
            <span className="usecase-arrow" aria-hidden="true">
              Read guide
            </span>
          </Link>
        ))}
      </section>

      <div className="docs-index">
        {docSections
          .filter((section) => section !== "Basics")
          .map((section) => {
            const pages = docs.filter((d) => d.section === section);
            if (pages.length === 0) return null;
            return (
              <section key={section}>
                <h2>{section}</h2>
                <div className="docs-grid">
                  {pages.map((d) => (
                    <Link key={d.slug} href={`/docs/${d.slug}/`} className="more-item">
                      <h3>{d.title}</h3>
                      <p>{d.description}</p>
                    </Link>
                  ))}
                </div>
              </section>
            );
          })}
      </div>
    </div>
  );
}
