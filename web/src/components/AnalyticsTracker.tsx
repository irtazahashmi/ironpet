"use client";

import { usePathname } from "next/navigation";
import { useEffect, useRef } from "react";
import { isValidEventName, trackEvent, type AnalyticsProps } from "@/lib/analytics";

const TRACKED_HOME_SECTIONS = [
  "how",
  "use-cases",
  "companion",
  "iphone",
  "compare",
  "open-source",
  "faq",
  "install",
];

export function AnalyticsTracker() {
  const pathname = usePathname();
  const lastTrackedPathRef = useRef<string | null>(null);

  // Track page views on initial load and client-side route transitions.
  useEffect(() => {
    if (!pathname || lastTrackedPathRef.current === pathname) return;
    lastTrackedPathRef.current = pathname;
    trackEvent("page_view");
  }, [pathname]);

  // Track scroll depth via homepage section visibility (once per section per visit).
  useEffect(() => {
    if (pathname !== "/" || typeof IntersectionObserver === "undefined") return;

    const seen = new Set<string>();
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (!entry.isIntersecting) continue;
          const id = entry.target.id;
          if (!id || seen.has(id)) continue;
          seen.add(id);
          trackEvent("section_view", { section: id });
          observer.unobserve(entry.target);
        }
      },
      { threshold: 0.35 },
    );

    const targets: Element[] = [];
    for (const id of TRACKED_HOME_SECTIONS) {
      const el = document.getElementById(id);
      if (el) {
        targets.push(el);
        observer.observe(el);
      }
    }

    return () => {
      for (const el of targets) observer.unobserve(el);
      observer.disconnect();
    };
  }, [pathname]);

  // Track FAQ <details> opens and declarative data-track-event clicks across server/client pages.
  useEffect(() => {
    const onToggle = (e: Event) => {
      const target = e.target;
      if (!(target instanceof HTMLDetailsElement) || !target.open) return;
      const summary = target.querySelector("summary")?.textContent?.trim();
      if (!summary) return;
      trackEvent("faq_open", { question: summary });
    };

    const onClick = (e: MouseEvent) => {
      const target = e.target;
      if (!(target instanceof Element)) return;
      const tracked = target.closest<HTMLElement>("[data-track-event]");
      if (!tracked) return;
      const eventName = tracked.dataset.trackEvent;
      if (!eventName || !isValidEventName(eventName)) return;

      const props: AnalyticsProps = {};
      if (tracked.dataset.trackPlacement) props.placement = tracked.dataset.trackPlacement;
      if (tracked.dataset.trackLabel) props.label = tracked.dataset.trackLabel;
      if (tracked.dataset.trackItem) props.item = tracked.dataset.trackItem;
      trackEvent(eventName, props);
    };

    document.addEventListener("toggle", onToggle, true);
    document.addEventListener("click", onClick, true);
    return () => {
      document.removeEventListener("toggle", onToggle, true);
      document.removeEventListener("click", onClick, true);
    };
  }, []);

  return null;
}
