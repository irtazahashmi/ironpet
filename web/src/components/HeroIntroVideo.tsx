"use client";

import { useEffect, useRef, useState } from "react";

export function HeroIntroVideo() {
  const [voiceover, setVoiceover] = useState(false);
  const [paused, setPaused] = useState(false);
  const [reducedMotion, setReducedMotion] = useState(false);
  const previewRef = useRef<HTMLVideoElement>(null);
  const voiceoverRef = useRef<HTMLVideoElement>(null);

  useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    setReducedMotion(query.matches);
    const onChange = () => setReducedMotion(query.matches);
    query.addEventListener("change", onChange);
    return () => query.removeEventListener("change", onChange);
  }, []);

  useEffect(() => {
    if (voiceover || reducedMotion) return;
    const el = previewRef.current;
    if (!el) return;
    el.muted = true;
    if (paused) {
      el.pause();
    } else {
      el.play().catch(() => {
        // Autoplay blocked by browser settings; poster remains visible.
      });
    }
  }, [voiceover, reducedMotion, paused]);

  useEffect(() => {
    if (!voiceover) return;
    const el = voiceoverRef.current;
    if (!el) return;
    el.currentTime = 0;
    el.muted = false;
    el.play().catch(() => {});
  }, [voiceover]);

  function startVoiceover() {
    setVoiceover(true);
  }

  function togglePreviewPlayback() {
    setPaused((prev) => !prev);
  }

  return (
    <div className="hero-video-wrap">
      <div className={`hero-video-stage${voiceover ? " is-playing" : ""}`}>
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
          {voiceover ? (
            <video
              ref={voiceoverRef}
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
          ) : (
            <div className="hero-video-preview">
              {reducedMotion ? (
                <img
                  className="hero-video-poster"
                  src="/videos/intro.jpg"
                  width={1920}
                  height={1080}
                  alt="ironpet desktop app showing morning summary and Ghost"
                  fetchPriority="high"
                />
              ) : (
                <video
                  ref={previewRef}
                  className="hero-video-player is-preview"
                  muted
                  loop
                  playsInline
                  preload="metadata"
                  poster="/videos/intro.jpg"
                  width={1920}
                  height={1080}
                  aria-label="Muted looping preview of ironpet on macOS"
                >
                  <source src="/videos/intro.mp4" type="video/mp4" />
                </video>
              )}

              <div className="hero-video-overlay">
                <button
                  type="button"
                  className="hero-video-voiceover"
                  onClick={startVoiceover}
                >
                  <svg width="15" height="15" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                    <path d="M3.5 5.75H1.5v4.5h2l3.75 3V2.75l-3.75 3Zm7.2-1.1-.95.95a3.7 3.7 0 0 1 0 4.8l.95.95a5 5 0 0 0 0-6.7Zm1.9-1.9-.95.95a6.3 6.3 0 0 1 0 8.6l.95.95a7.6 7.6 0 0 0 0-10.5Z" />
                  </svg>
                  <span>Watch with voiceover</span>
                </button>

                {!reducedMotion && (
                  <button
                    type="button"
                    className="hero-video-pause"
                    onClick={togglePreviewPlayback}
                    aria-label={paused ? "Play preview video" : "Pause preview video"}
                    aria-pressed={paused}
                  >
                    {paused ? (
                      <svg width="13" height="13" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                        <path d="M4.5 2.75v10.5L13 8 4.5 2.75Z" />
                      </svg>
                    ) : (
                      <svg width="13" height="13" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                        <rect x="3.5" y="3" width="3.2" height="10" rx="1" />
                        <rect x="9.3" y="3" width="3.2" height="10" rx="1" />
                      </svg>
                    )}
                    <span>{paused ? "Play" : "Pause"}</span>
                  </button>
                )}
              </div>
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
