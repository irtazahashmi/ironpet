"use client";

import { useEffect, useRef, useState } from "react";

export function HeroIntroVideo() {
  const [reducedMotion, setReducedMotion] = useState(false);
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
      return;
    }
    el.muted = true;
    el.play().catch(() => {
      // Autoplay blocked by browser settings; poster remains visible.
    });
  }, [reducedMotion]);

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
          onClick={togglePlay}
          aria-label="ironpet desktop preview showing Ghost reading local Memory, asking before sending a reply, and asking before running a Claude Code test command"
        >
          <source src="/videos/intro.mp4" type="video/mp4" />
        </video>
      </div>
    </div>
  );
}
