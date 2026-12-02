"use client";

import { useEffect, useRef, useState } from "react";

export function HeroIntroVideo() {
  const [started, setStarted] = useState(false);
  const videoRef = useRef<HTMLVideoElement>(null);

  useEffect(() => {
    if (!started) return;
    const el = videoRef.current;
    if (!el) return;
    el.muted = false;
    el.play().catch(() => {});
  }, [started]);

  return (
    <div className="hero-video-wrap">
      <div className={`hero-video-stage${started ? " is-playing" : ""}`}>
        <img
          className="hero-video-bg"
          src="/videos/stage-backdrop.jpg"
          width={1920}
          height={1080}
          alt=""
          aria-hidden="true"
          fetchPriority="high"
        />
        <div className="hero-video-frame">
          {!started ? (
            <button
              type="button"
              className="hero-video-play"
              onClick={() => setStarted(true)}
              aria-label="Play ironpet intro video with voiceover"
            >
              <img
                src="/videos/intro.jpg"
                width={1920}
                height={1080}
                alt="ironpet light-mode desktop app showing morning summary and Ghost"
                fetchPriority="high"
              />
              <span className="hero-video-play-icon" aria-hidden="true">
                <svg viewBox="0 0 16 16" fill="currentColor">
                  <path d="M5 2.5v11l9-5.5z" />
                </svg>
              </span>
            </button>
          ) : (
            <video
              ref={videoRef}
              className="hero-video-player"
              controls
              playsInline
              preload="auto"
              poster="/videos/intro.jpg"
              width={1920}
              height={1080}
              aria-label="ironpet narrated intro video"
            >
              <source src="/videos/intro.mp4" type="video/mp4" />
              <track kind="captions" src="/videos/intro.vtt" srcLang="en" label="English" />
            </video>
          )}
        </div>
      </div>
    </div>
  );
}
