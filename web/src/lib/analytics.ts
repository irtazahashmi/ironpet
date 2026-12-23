export type AnalyticsEventName =
  | "page_view"
  | "download_click"
  | "app_store_click"
  | "copy_command"
  | "github_click"
  | "demo_interact"
  | "faq_open"
  | "section_view"
  | "outbound_click";

export type AnalyticsOs = "macos" | "ios" | "windows" | "linux" | "android" | "other";
export type AnalyticsDevice = "desktop" | "mobile" | "tablet";
export type AnalyticsProps = Record<string, string | number | boolean | null | undefined>;

export interface WebsiteEventRow {
  session_id: string;
  event_name: AnalyticsEventName;
  path: string;
  referrer_host: string | null;
  utm_source: string | null;
  utm_medium: string | null;
  utm_campaign: string | null;
  os: AnalyticsOs;
  device: AnalyticsDevice;
  viewport_w: number | null;
  props: Record<string, string | number | boolean>;
}

const SESSION_STORAGE_KEY = "ironpet:analytics-session:v1";
const UTM_STORAGE_KEY = "ironpet:analytics-utm:v1";

const VALID_EVENTS: ReadonlySet<string> = new Set<AnalyticsEventName>([
  "page_view",
  "download_click",
  "app_store_click",
  "copy_command",
  "github_click",
  "demo_interact",
  "faq_open",
  "section_view",
  "outbound_click",
]);

export function isValidEventName(name: string): name is AnalyticsEventName {
  return VALID_EVENTS.has(name);
}

function truncate(value: string | null | undefined, max: number): string | null {
  if (!value) return null;
  const trimmed = value.trim();
  if (!trimmed) return null;
  return trimmed.length > max ? trimmed.slice(0, max) : trimmed;
}

export function normalizePath(pathname: string): string {
  const trimmed = pathname.trim();
  if (!trimmed) return "/";
  const withLeadingSlash = trimmed.startsWith("/") ? trimmed : `/${trimmed}`;
  return withLeadingSlash.length > 256 ? withLeadingSlash.slice(0, 256) : withLeadingSlash;
}

export function detectOs(userAgent: string, platform = ""): AnalyticsOs {
  const ua = userAgent.toLowerCase();
  const plat = platform.toLowerCase();
  if (ua.includes("iphone") || ua.includes("ipad") || ua.includes("ipod")) return "ios";
  if (ua.includes("android")) return "android";
  if (ua.includes("mac os") || ua.includes("macintosh") || plat.includes("mac")) return "macos";
  if (ua.includes("windows") || plat.includes("win")) return "windows";
  if (ua.includes("linux") || ua.includes("x11") || plat.includes("linux")) return "linux";
  return "other";
}

export function detectDevice(userAgent: string, viewportW?: number | null): AnalyticsDevice {
  const ua = userAgent.toLowerCase();
  if (ua.includes("ipad") || ua.includes("tablet")) return "tablet";
  if (ua.includes("mobile") || ua.includes("iphone") || ua.includes("ipod")) return "mobile";
  if (ua.includes("android")) return "tablet";
  if (typeof viewportW === "number" && viewportW > 0 && viewportW < 640) return "mobile";
  return "desktop";
}

export function extractReferrerHost(referrer: string, currentHost: string): string | null {
  if (!referrer) return null;
  try {
    const url = new URL(referrer);
    if (url.protocol !== "http:" && url.protocol !== "https:") return null;
    const host = url.hostname.toLowerCase();
    if (!host || host === currentHost.toLowerCase()) return null;
    return truncate(host, 128);
  } catch {
    return null;
  }
}

export interface UtmParams {
  utm_source: string | null;
  utm_medium: string | null;
  utm_campaign: string | null;
}

export function extractUtmParams(search: string): UtmParams {
  const params = new URLSearchParams(search);
  return {
    utm_source: truncate(params.get("utm_source"), 100),
    utm_medium: truncate(params.get("utm_medium"), 100),
    utm_campaign: truncate(params.get("utm_campaign"), 100),
  };
}

export function sanitizeProps(props?: AnalyticsProps): Record<string, string | number | boolean> {
  if (!props) return {};
  const clean: Record<string, string | number | boolean> = {};
  for (const [key, val] of Object.entries(props)) {
    if (val === undefined || val === null) continue;
    const safeKey = key.slice(0, 48);
    if (!safeKey) continue;
    if (typeof val === "string") {
      const trimmed = val.trim();
      if (trimmed) clean[safeKey] = trimmed.slice(0, 160);
    } else if (typeof val === "number" && Number.isFinite(val)) {
      clean[safeKey] = val;
    } else if (typeof val === "boolean") {
      clean[safeKey] = val;
    }
  }
  return clean;
}

export function buildEventPayload(input: {
  sessionId: string;
  eventName: AnalyticsEventName;
  path: string;
  referrerHost?: string | null;
  utm?: UtmParams;
  os: AnalyticsOs;
  device: AnalyticsDevice;
  viewportW?: number | null;
  props?: AnalyticsProps;
}): WebsiteEventRow {
  const vw =
    typeof input.viewportW === "number" && Number.isFinite(input.viewportW) && input.viewportW > 0
      ? Math.min(Math.round(input.viewportW), 10000)
      : null;

  return {
    session_id: input.sessionId,
    event_name: input.eventName,
    path: normalizePath(input.path),
    referrer_host: truncate(input.referrerHost ?? null, 128),
    utm_source: truncate(input.utm?.utm_source ?? null, 100),
    utm_medium: truncate(input.utm?.utm_medium ?? null, 100),
    utm_campaign: truncate(input.utm?.utm_campaign ?? null, 100),
    os: input.os,
    device: input.device,
    viewport_w: vw,
    props: sanitizeProps(input.props),
  };
}

function generateUuid(): string {
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return crypto.randomUUID();
  }
  // Fallback RFC 4122 v4 UUID using crypto.getRandomValues or Math.random.
  const bytes = new Uint8Array(16);
  if (typeof crypto !== "undefined" && typeof crypto.getRandomValues === "function") {
    crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < 16; i += 1) bytes[i] = Math.floor(Math.random() * 256);
  }
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

let memorySessionId: string | null = null;

function getSessionId(): string {
  if (typeof window === "undefined") return generateUuid();
  try {
    const existing = window.sessionStorage.getItem(SESSION_STORAGE_KEY);
    if (existing) return existing;
    const fresh = generateUuid();
    window.sessionStorage.setItem(SESSION_STORAGE_KEY, fresh);
    return fresh;
  } catch {
    if (!memorySessionId) memorySessionId = generateUuid();
    return memorySessionId;
  }
}

function getSessionUtm(): UtmParams {
  if (typeof window === "undefined") {
    return { utm_source: null, utm_medium: null, utm_campaign: null };
  }
  const fromUrl = extractUtmParams(window.location.search);
  const hasUrlUtm = Boolean(fromUrl.utm_source || fromUrl.utm_medium || fromUrl.utm_campaign);
  try {
    if (hasUrlUtm) {
      window.sessionStorage.setItem(UTM_STORAGE_KEY, JSON.stringify(fromUrl));
      return fromUrl;
    }
    const cached = window.sessionStorage.getItem(UTM_STORAGE_KEY);
    if (cached) {
      const parsed = JSON.parse(cached) as Partial<UtmParams>;
      return {
        utm_source: truncate(parsed.utm_source ?? null, 100),
        utm_medium: truncate(parsed.utm_medium ?? null, 100),
        utm_campaign: truncate(parsed.utm_campaign ?? null, 100),
      };
    }
  } catch {
    // Ignore storage errors in private browsing.
  }
  return fromUrl;
}

export interface AnalyticsConfig {
  url: string;
  anonKey: string;
}

export function getAnalyticsConfig(
  env: Record<string, string | undefined> = {
    NEXT_PUBLIC_SUPABASE_URL: process.env.NEXT_PUBLIC_SUPABASE_URL,
    NEXT_PUBLIC_SUPABASE_ANON_KEY: process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY,
  },
): AnalyticsConfig | null {
  const rawUrl = env.NEXT_PUBLIC_SUPABASE_URL?.trim();
  const anonKey = env.NEXT_PUBLIC_SUPABASE_ANON_KEY?.trim();
  if (!rawUrl || !anonKey) return null;
  // Never allow a Supabase secret/service key to be used from browser code.
  if (anonKey.startsWith("sb_secret_")) return null;
  const url = rawUrl.replace(/\/+$/, "");
  if (!url.startsWith("https://") && !url.startsWith("http://")) return null;
  return { url, anonKey };
}

export function sendEventRow(
  row: WebsiteEventRow,
  config: AnalyticsConfig,
  fetchImpl: typeof fetch = fetch,
): void {
  try {
    const promise = fetchImpl(`${config.url}/rest/v1/website_events`, {
      method: "POST",
      keepalive: true,
      headers: {
        apikey: config.anonKey,
        Authorization: `Bearer ${config.anonKey}`,
        "Content-Type": "application/json",
        Prefer: "return=minimal",
      },
      body: JSON.stringify(row),
    });
    void promise.catch(() => {
      // Never surface analytics network errors to visitors.
    });
  } catch {
    // Ignore synchronous fetch errors.
  }
}

export function trackEvent(eventName: AnalyticsEventName, props?: AnalyticsProps): void {
  if (typeof window === "undefined") return;
  const config = getAnalyticsConfig();
  if (!config) return;

  const ua = typeof navigator !== "undefined" ? navigator.userAgent : "";
  const platform = typeof navigator !== "undefined" ? navigator.platform : "";
  const viewportW = typeof window.innerWidth === "number" ? window.innerWidth : null;

  const row = buildEventPayload({
    sessionId: getSessionId(),
    eventName,
    path: window.location.pathname,
    referrerHost: extractReferrerHost(document.referrer, window.location.hostname),
    utm: getSessionUtm(),
    os: detectOs(ua, platform),
    device: detectDevice(ua, viewportW),
    viewportW,
    props,
  });

  sendEventRow(row, config);
}
