"use client";

import Link from "next/link";
import { useRelease } from "@/components/ReleaseProvider";
import type { Release } from "@/lib/release";
import { site } from "@/lib/site";

export function Footer({ release: initialRelease }: { release: Release }) {
  const release = useRelease(initialRelease);
  return (
    <footer className="footer">
      <div className="footer-inner">
        <div className="footer-brand">
          <span className="wordmark">
            <img src="/icon.png" alt="" width={30} height={30} />
            <span>ironpet</span>
          </span>
          <p>{site.tagline}</p>
          <p className="footer-fine">Free and open source under the MIT license.</p>
          <a
            className="footer-badge"
            href="https://www.opensourcealternatives.to"
            target="_blank"
            rel="noopener noreferrer"
          >
            <img
              src="https://www.opensourcealternatives.to/badge-osa.svg"
              alt="As seen on Open Source Alternatives"
              height={28}
            />
          </a>
        </div>
        <div>
          <h2>Product</h2>
          <a href={release.dmgUrl}>Download for Mac</a>
          <a href={site.appStore}>iPhone app</a>
          <Link href="/download/">All install options</Link>
          <Link href="/docs/">Docs</Link>
        </div>
        <div>
          <h2>Resources</h2>
          <Link href="/faq/">FAQ</Link>
          <Link href="/blog/">Blog</Link>
          <Link href="/docs/privacy/">Privacy</Link>
          <Link href="/docs/benchmarks/">Benchmarks</Link>
          <Link href="/vs/openai-skydive/">vs OpenAI Skydive</Link>
          <Link href="/vs/codex-pet/">vs Codex Pet</Link>
          <a href={site.releases}>Release notes</a>
        </div>
        <div>
          <h2>Project</h2>
          <a href={site.repo}>GitHub</a>
          <a href={site.security}>Security</a>
          <a href={site.license}>License</a>
        </div>
      </div>
    </footer>
  );
}
