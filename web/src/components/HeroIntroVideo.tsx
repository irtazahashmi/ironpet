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
          controls
          preload="auto"
          poster="/videos/intro.jpg"
          width={1920}
          height={1080}
          aria-label="ironpet narrated intro video"
        >
          <source src="/videos/intro.mp4" type="video/mp4" />
          <track kind="captions" src="/videos/intro.vtt" srcLang="en" label="English" />
        </video>
      </div>
    </div>
  );
}
