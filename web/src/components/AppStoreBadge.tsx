import { site } from "@/lib/site";

/** Apple's official "Download on the App Store" badge, which Apple asks to be shown unaltered and no smaller than 40px tall. */
export function AppStoreBadge({ height = 48 }: { height?: number }) {
  return (
    <a className="app-store-badge" href={site.appStore} aria-label="Download ironpet on the App Store">
      <img src="/app-store-badge.svg" width={Math.round((height * 119.66407) / 40)} height={height} alt="" />
    </a>
  );
}
