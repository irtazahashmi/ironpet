import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  buildEventPayload,
  detectDevice,
  detectOs,
  extractReferrerHost,
  extractUtmParams,
  getAnalyticsConfig,
  isValidEventName,
  normalizePath,
  sanitizeProps,
  sendEventRow,
} from "./analytics.ts";

describe("website analytics helpers", () => {
  it("detects coarse OS buckets", () => {
    assert.equal(detectOs("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)"), "macos");
    assert.equal(detectOs("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)"), "ios");
    assert.equal(detectOs("Mozilla/5.0 (Windows NT 10.0; Win64; x64)"), "windows");
    assert.equal(detectOs("Mozilla/5.0 (X11; Linux x86_64)"), "linux");
    assert.equal(detectOs("Mozilla/5.0 (Linux; Android 14; Pixel 8) Mobile"), "android");
    assert.equal(detectOs("curl/8.7.1"), "other");
  });

  it("detects device class", () => {
    assert.equal(detectDevice("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", 1440), "desktop");
    assert.equal(detectDevice("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) Mobile", 390), "mobile");
    assert.equal(detectDevice("Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X)", 820), "tablet");
    assert.equal(detectDevice("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", 400), "mobile");
  });

  it("strips referrer paths and ignores same-origin referrers", () => {
    assert.equal(
      extractReferrerHost("https://news.ycombinator.com/item?id=12345", "ironpet.ai"),
      "news.ycombinator.com",
    );
    assert.equal(extractReferrerHost("https://ironpet.ai/docs/", "ironpet.ai"), null);
    assert.equal(extractReferrerHost("javascript:alert(1)", "ironpet.ai"), null);
    assert.equal(extractReferrerHost("", "ironpet.ai"), null);
  });

  it("extracts and truncates UTM parameters", () => {
    const utm = extractUtmParams("?utm_source=hn&utm_medium=social&utm_campaign=launch_2026");
    assert.deepEqual(utm, {
      utm_source: "hn",
      utm_medium: "social",
      utm_campaign: "launch_2026",
    });
    const longSource = "a".repeat(150);
    assert.equal(extractUtmParams(`?utm_source=${longSource}`).utm_source?.length, 100);
  });

  it("validates event names and normalizes paths", () => {
    assert.equal(isValidEventName("download_click"), true);
    assert.equal(isValidEventName("unknown_event"), false);
    assert.equal(normalizePath(""), "/");
    assert.equal(normalizePath("download/"), "/download/");
    assert.equal(normalizePath(`/${"x".repeat(300)}`).length, 256);
  });

  it("sanitizes props and builds a valid row payload", () => {
    assert.deepEqual(
      sanitizeProps({ placement: " hero ", version: "1.2.3", empty: "   ", skip: undefined, count: 2, ok: true }),
      { placement: "hero", version: "1.2.3", count: 2, ok: true },
    );

    const row = buildEventPayload({
      sessionId: "00000000-0000-4000-8000-000000000001",
      eventName: "download_click",
      path: "/download/",
      referrerHost: "github.com",
      utm: { utm_source: "readme", utm_medium: null, utm_campaign: null },
      os: "macos",
      device: "desktop",
      viewportW: 1440.4,
      props: { placement: "download_page", version: "0.9.1" },
    });

    assert.equal(row.event_name, "download_click");
    assert.equal(row.viewport_w, 1440);
    assert.equal(row.referrer_host, "github.com");
    assert.deepEqual(row.props, { placement: "download_page", version: "0.9.1" });
  });

  it("returns null config when env vars are missing or use a secret key, and sends POST with keepalive when configured", () => {
    assert.equal(getAnalyticsConfig({}), null);
    assert.equal(getAnalyticsConfig({ NEXT_PUBLIC_SUPABASE_URL: "https://abc.supabase.co" }), null);
    assert.equal(
      getAnalyticsConfig({
        NEXT_PUBLIC_SUPABASE_URL: "https://abc.supabase.co",
        NEXT_PUBLIC_SUPABASE_ANON_KEY: "sb_secret_should_never_be_in_browser",
      }),
      null,
    );

    const config = getAnalyticsConfig({
      NEXT_PUBLIC_SUPABASE_URL: "https://abc.supabase.co/",
      NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon-key-123",
    });
    assert.deepEqual(config, { url: "https://abc.supabase.co", anonKey: "anon-key-123" });

    const calls: Array<{ url: string; init?: RequestInit }> = [];
    const mockFetch = ((input: string | URL | Request, init?: RequestInit) => {
      calls.push({ url: String(input), init });
      return Promise.resolve(new Response(null, { status: 201 }));
    }) as typeof fetch;

    const row = buildEventPayload({
      sessionId: "00000000-0000-4000-8000-000000000001",
      eventName: "page_view",
      path: "/",
      os: "macos",
      device: "desktop",
    });

    sendEventRow(row, config!, mockFetch);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, "https://abc.supabase.co/rest/v1/website_events");
    assert.equal(calls[0].init?.method, "POST");
    assert.equal(calls[0].init?.keepalive, true);
    const headers = calls[0].init?.headers as Record<string, string>;
    assert.equal(headers.apikey, "anon-key-123");
    assert.equal(headers.Authorization, "Bearer anon-key-123");
    assert.equal(headers.Prefer, "return=minimal");
  });
});
