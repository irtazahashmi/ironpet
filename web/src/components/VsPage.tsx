import Link from "next/link";
import { DownloadButtons } from "@/components/DownloadButtons";
import { latestRelease } from "@/lib/release";
import { site } from "@/lib/site";

export type VsTone = "yes" | "partial" | "no" | "paid";

export type VsCell = {
  tone: VsTone;
  headline: string;
  detail: string;
};

export type VsRow = {
  aspect: string;
  ironpet: VsCell;
  other: VsCell;
};

export type VsFaq = {
  q: string;
  a: string;
};

export type VsPageProps = {
  title: string;
  intro: string;
  otherName: string;
  otherPill: string;
  otherPillTone: "paid" | "muted";
  otherSub: string;
  rows: VsRow[];
  pickIronpet: string[];
  pickOther: string[];
  extraTitle?: string;
  extraBody?: string;
  faq: VsFaq[];
  crossLink: { href: string; label: string };
};

function StatusMark({ tone }: { tone: VsTone }) {
  if (tone === "yes") {
    return (
      <span className="compare-mark is-yes" aria-hidden="true">
        <svg width={12} height={12} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={2.4} strokeLinecap="round" strokeLinejoin="round">
          <path d="M3.2 8.4l3.1 3.1 6.5-6.8" />
        </svg>
      </span>
    );
  }
  if (tone === "paid") {
    return (
      <span className="compare-mark is-paid" aria-hidden="true">
        $
      </span>
    );
  }
  if (tone === "partial") {
    return (
      <span className="compare-mark is-partial" aria-hidden="true">
        <svg width={10} height={10} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={2.4} strokeLinecap="round">
          <path d="M3.5 8h9" />
        </svg>
      </span>
    );
  }
  return (
    <span className="compare-mark is-no" aria-hidden="true">
      <svg width={10} height={10} viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={2.4} strokeLinecap="round">
        <path d="M4.2 4.2l7.6 7.6M11.8 4.2l-7.6 7.6" />
      </svg>
    </span>
  );
}

function CellContent({ cell }: { cell: VsCell }) {
  return (
    <div className="compare-cell">
      <div className="compare-cell-head">
        <StatusMark tone={cell.tone} />
        <span className="compare-cell-title">{cell.headline}</span>
      </div>
      <p className="compare-cell-detail">{cell.detail}</p>
    </div>
  );
}

export async function VsPage({
  title,
  intro,
  otherName,
  otherPill,
  otherPillTone,
  otherSub,
  rows,
  pickIronpet,
  pickOther,
  extraTitle,
  extraBody,
  faq,
  crossLink,
}: VsPageProps) {
  const release = await latestRelease();

  return (
    <div className="page">
      <header className="page-head">
        <h1>{title}</h1>
        <p>{intro}</p>
        <div style={{ marginTop: 24 }}>
          <DownloadButtons
            release={release}
            secondary={{ href: site.repo, label: "View on GitHub", external: true }}
          />
        </div>
      </header>

      <div className="compare-stack">
        <div className="compare-wrap">
          <table className="compare-table">
            <thead>
              <tr>
                <th scope="col" className="compare-col-aspect">
                  <span className="compare-col-kicker">Side by side</span>
                </th>
                <th scope="col" className="is-ironpet">
                  <div className="compare-head-row">
                    <span className="compare-head-brand">
                      <img src="/icon.png" alt="" width={22} height={22} />
                      <span>ironpet</span>
                    </span>
                    <span className="compare-head-pill is-free">Free · Local</span>
                  </div>
                  <span className="compare-head-sub">MIT open source · Mac, iPhone, and Watch</span>
                </th>
                <th scope="col">
                  <div className="compare-head-row">
                    <span className="compare-head-brand">{otherName}</span>
                    <span className={`compare-head-pill is-${otherPillTone}`}>{otherPill}</span>
                  </div>
                  <span className="compare-head-sub">{otherSub}</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {rows.map((row) => (
                <tr key={row.aspect}>
                  <th scope="row">{row.aspect}</th>
                  <td className="is-ironpet" data-label="ironpet">
                    <CellContent cell={row.ironpet} />
                  </td>
                  <td data-label={otherName}>
                    <CellContent cell={row.other} />
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>

        <div className="download-options" style={{ marginTop: 16 }}>
          <section className="option option-featured">
            <span className="option-tag">Pick ironpet if</span>
            <h2>You want a free, local companion across every agent</h2>
            <ul style={{ margin: "12px 0 0", paddingLeft: 20, lineHeight: 1.7 }}>
              {pickIronpet.map((item) => (
                <li key={item}>{item}</li>
              ))}
            </ul>
          </section>

          <section className="option">
            <span className="option-tag">Pick {otherName} if</span>
            <h2>You prefer {otherName}&apos;s built-in setup</h2>
            <ul style={{ margin: "12px 0 0", paddingLeft: 20, lineHeight: 1.7 }}>
              {pickOther.map((item) => (
                <li key={item}>{item}</li>
              ))}
            </ul>
          </section>

          {extraTitle && extraBody && (
            <section className="option">
              <h2>{extraTitle}</h2>
              <p>{extraBody}</p>
            </section>
          )}
        </div>

        <section style={{ marginTop: 24 }} aria-labelledby="vs-faq-title">
          <h2 id="vs-faq-title" style={{ marginBottom: 16 }}>
            Common questions
          </h2>
          <div className="faq">
            {faq.map((item) => (
              <details key={item.q}>
                <summary>{item.q}</summary>
                <p>{item.a}</p>
              </details>
            ))}
          </div>
        </section>

        <p className="muted" style={{ marginTop: 20 }}>
          Also compare:{" "}
          <Link className="text-link" href={crossLink.href}>
            {crossLink.label}
          </Link>{" "}
          ·{" "}
          <Link className="text-link" href="/download/">
            Download ironpet
          </Link>
        </p>
      </div>
    </div>
  );
}
