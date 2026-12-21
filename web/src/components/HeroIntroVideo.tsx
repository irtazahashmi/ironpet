"use client";

import { trackEvent } from "@/lib/analytics";
import { useEffect, useRef, useState } from "react";

const POSTER_TIME = 14.8;

const CAPTIONS = [
  { start: 0, text: "Ask Ghost to prep your 11:00 call, reply to Sam, and check Claude Code." },
  { start: 4.2, text: "Reads Maya's local Memory and meeting notes, then pins her brief to Inbox." },
  { start: 7.8, text: "Drafts Sam's Mail reply and asks for your approval before sending." },
  { start: 11.95, text: "Pauses Claude Code before running tests until you click Allow." },
  { start: 18.8, text: "All caught up — brief pinned, email sent, and 24 tests passed." },
] as const;

function captionIndexForTime(t: number): number {
  for (let i = CAPTIONS.length - 1; i >= 0; i--) {
    if (t >= CAPTIONS[i].start) return i;
  }
  return 0;
}

export function HeroIntroVideo() {
  const [reducedMotion, setReducedMotion] = useState(false);
  const [activeIndex, setActiveIndex] = useState(0);
  const videoRef = useRef<HTMLVideoElement>(null);

  useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    setReducedMotion(query.matches);
    const onChange = () => setReducedMotion(query.matches);
    query.addEventListener("change", onChange);
    return () => query.removeEventListener("change", onChange);
  }, []);

  useEffect(() => {
    const el = videoRef.current;
    if (!el) return;
    if (reducedMotion) {
      el.pause();
      setActiveIndex(captionIndexForTime(POSTER_TIME));
      return;
    }
    el.muted = true;
    el.play().catch(() => {
      // Autoplay blocked by browser settings; poster remains visible.
      setActiveIndex(captionIndexForTime(POSTER_TIME));
    });
  }, [reducedMotion]);

  useEffect(() => {
    const el = videoRef.current;
    if (!el) return;

    const onTimeUpdate = () => {
      const idx = captionIndexForTime(el.currentTime);
      setActiveIndex((prev) => (prev === idx ? prev : idx));
    };

    el.addEventListener("timeupdate", onTimeUpdate);
    el.addEventListener("seeked", onTimeUpdate);
    return () => {
      el.removeEventListener("timeupdate", onTimeUpdate);
      el.removeEventListener("seeked", onTimeUpdate);
    };
  }, []);

  const togglePlay = () => {
    const el = videoRef.current;
    if (!el) return;
    if (el.paused) {
      el.play().catch(() => {});
    } else {
      el.pause();
    }
  };

  return (
    <div className="hero-video-wrap">
      <div className="hero-video-frame">
        <video
          ref={videoRef}
          className="hero-video-player"
          autoPlay={!reducedMotion}
          muted
          loop
          playsInline
          preload="auto"
          poster="/videos/intro.jpg"
          width={1920}
          height={1200}
          onClick={() => {
            trackEvent("demo_interact", { demo: "hero_video", action: "toggle_play" });
            togglePlay();
          }}
          aria-label="ironpet desktop preview showing Ghost reading local Memory, asking before sending a reply, and asking before running a Claude Code test command"
        >
          <source src="/videos/intro.mp4" type="video/mp4" />
        </video>
        <div className="hero-video-subtitle-wrap" aria-hidden="true">
          <p key={activeIndex} className="hero-video-subtitle">
            {CAPTIONS[activeIndex].text}
          </p>
        </div>
      </div>
    </div>
  );
}
