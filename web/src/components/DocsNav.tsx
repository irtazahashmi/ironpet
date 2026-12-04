"use client";

import Link from "next/link";
import { useEffect, useState } from "react";

export type DocsNavSection = {
  name: string;
  pages: { slug: string; title: string }[];
};

export function DocsNav({
  sections,
  current,
  currentTitle,
}: {
  sections: DocsNavSection[];
  current?: string;
  currentTitle?: string;
}) {
  const [open, setOpen] = useState(false);

  useEffect(() => setOpen(false), [current]);

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") setOpen(false);
    };
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [open]);

  return (
    <nav className={`docs-nav${open ? " is-open" : ""}`} aria-label="Docs">
      <button
        type="button"
        className="docs-nav-toggle"
        aria-expanded={open}
        aria-controls="docs-nav-list"
        onClick={() => setOpen((v) => !v)}
      >
        <span className="docs-nav-toggle-label">
          <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
            <path
              d="M2.5 4h11M2.5 8h11M2.5 12h7.5"
              stroke="currentColor"
              strokeWidth="1.5"
              strokeLinecap="round"
            />
          </svg>
          <span className="docs-nav-toggle-kicker">Docs</span>
          {currentTitle && (
            <>
              <span className="docs-nav-toggle-sep" aria-hidden="true">
                /
              </span>
              <span className="docs-nav-toggle-current">{currentTitle}</span>
            </>
          )}
        </span>
        <svg className="docs-nav-toggle-chevron" width="14" height="14" viewBox="0 0 12 12" aria-hidden="true">
          <path
            d="M2.5 4.5 6 8l3.5-3.5"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.6"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        </svg>
      </button>
      <div id="docs-nav-list" className="docs-nav-list">
        {sections.map((section) => (
          <div key={section.name}>
            <h2>{section.name}</h2>
            {section.pages.map((d) => (
              <Link
                key={d.slug}
                href={`/docs/${d.slug}/`}
                aria-current={d.slug === current ? "page" : undefined}
                onClick={() => setOpen(false)}
              >
                {d.title}
              </Link>
            ))}
          </div>
        ))}
      </div>
    </nav>
  );
}
