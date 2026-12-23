-- Website analytics schema for ironpet.ai (Supabase / Postgres).
-- Run this once in the Supabase SQL Editor (or apply as a migration).
--
-- Privacy design:
--   * Cookieless: session_id is a random per-tab UUID from sessionStorage.
--   * No IP addresses, user agents, or PII are stored.
--   * Referrers are reduced to hostname only (e.g. "news.ycombinator.com").
--   * Strict insert-only RLS: the public anon key can INSERT validated events,
--     and cannot SELECT, UPDATE, or DELETE anything.

create table if not exists public.website_events (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  session_id uuid not null,
  event_name text not null check (
    event_name in (
      'page_view',
      'download_click',
      'app_store_click',
      'copy_command',
      'github_click',
      'demo_interact',
      'faq_open',
      'section_view',
      'outbound_click'
    )
  ),
  path text not null check (char_length(path) between 1 and 256),
  referrer_host text check (referrer_host is null or char_length(referrer_host) <= 128),
  utm_source text check (utm_source is null or char_length(utm_source) <= 100),
  utm_medium text check (utm_medium is null or char_length(utm_medium) <= 100),
  utm_campaign text check (utm_campaign is null or char_length(utm_campaign) <= 100),
  os text check (os is null or os in ('macos', 'ios', 'windows', 'linux', 'android', 'other')),
  device text check (device is null or device in ('desktop', 'mobile', 'tablet')),
  viewport_w smallint check (viewport_w is null or (viewport_w > 0 and viewport_w <= 10000)),
  props jsonb not null default '{}'::jsonb check (
    jsonb_typeof(props) = 'object' and octet_length(props::text) <= 2048
  )
);

-- Indexes for time-range dashboard queries, event breakdowns, and session funnels.
create index if not exists idx_website_events_created_at
  on public.website_events (created_at desc);

create index if not exists idx_website_events_event_created
  on public.website_events (event_name, created_at desc);

create index if not exists idx_website_events_path_created
  on public.website_events (path, created_at desc);

create index if not exists idx_website_events_session_created
  on public.website_events (session_id, created_at);

-- Strict insert-only Row Level Security for the public anon key.
alter table public.website_events enable row level security;

revoke all on table public.website_events from public, anon, authenticated;
grant insert on table public.website_events to anon, authenticated;

drop policy if exists website_events_anon_insert on public.website_events;
create policy website_events_anon_insert
  on public.website_events
  for insert
  to anon, authenticated
  with check (true);

-- ---------------------------------------------------------------------------
-- Ready-to-query views (visible in Supabase Dashboard / SQL Editor only).
-- ---------------------------------------------------------------------------

create or replace view public.website_daily_summary
with (security_invoker = true) as
select
  date_trunc('day', created_at)::date as day,
  count(distinct session_id) as sessions,
  count(*) filter (where event_name = 'page_view') as page_views,
  count(*) filter (where event_name = 'download_click') as dmg_clicks,
  count(*) filter (where event_name = 'app_store_click') as app_store_clicks,
  count(*) filter (where event_name = 'copy_command') as command_copies,
  count(*) filter (where event_name = 'github_click') as github_clicks,
  count(distinct session_id) filter (
    where event_name in ('download_click', 'app_store_click', 'copy_command')
  ) as download_sessions,
  round(
    100.0 * count(distinct session_id) filter (
      where event_name in ('download_click', 'app_store_click', 'copy_command')
    ) / nullif(count(distinct session_id), 0),
    2
  ) as download_conversion_pct
from public.website_events
group by 1
order by 1 desc;

create or replace view public.website_downloads_breakdown
with (security_invoker = true) as
select
  event_name,
  coalesce(props ->> 'placement', props ->> 'command', 'unknown') as source,
  coalesce(props ->> 'version', '') as version,
  count(*) as clicks,
  count(distinct session_id) as unique_sessions
from public.website_events
where event_name in ('download_click', 'app_store_click', 'copy_command')
  and created_at >= now() - interval '30 days'
group by 1, 2, 3
order by clicks desc;

create or replace view public.website_top_pages
with (security_invoker = true) as
select
  path,
  count(*) as page_views,
  count(distinct session_id) as unique_sessions
from public.website_events
where event_name = 'page_view'
  and created_at >= now() - interval '30 days'
group by 1
order by unique_sessions desc, page_views desc;

create or replace view public.website_referrers
with (security_invoker = true) as
with session_sources as (
  select distinct on (session_id)
    session_id,
    coalesce(referrer_host, '(direct)') as referrer_host,
    coalesce(utm_source, '') as utm_source,
    coalesce(utm_campaign, '') as utm_campaign
  from public.website_events
  where created_at >= now() - interval '30 days'
  order by session_id, created_at asc
),
converting_sessions as (
  select distinct session_id
  from public.website_events
  where event_name in ('download_click', 'app_store_click', 'copy_command')
    and created_at >= now() - interval '30 days'
)
select
  s.referrer_host,
  s.utm_source,
  s.utm_campaign,
  count(*) as sessions,
  count(c.session_id) as download_sessions,
  round(100.0 * count(c.session_id) / nullif(count(*), 0), 2) as conversion_pct
from session_sources s
left join converting_sessions c on c.session_id = s.session_id
group by 1, 2, 3
order by sessions desc;

create or replace view public.website_engagement
with (security_invoker = true) as
select
  event_name,
  coalesce(
    props ->> 'demo',
    props ->> 'section',
    props ->> 'question',
    props ->> 'placement',
    'other'
  ) as target,
  coalesce(props ->> 'item', props ->> 'action', '') as detail,
  count(*) as events,
  count(distinct session_id) as unique_sessions
from public.website_events
where event_name in ('demo_interact', 'faq_open', 'section_view', 'github_click', 'outbound_click')
  and created_at >= now() - interval '30 days'
group by 1, 2, 3
order by events desc;

create or replace view public.website_os_breakdown
with (security_invoker = true) as
with session_os as (
  select distinct on (session_id)
    session_id,
    coalesce(os, 'other') as os,
    coalesce(device, 'desktop') as device
  from public.website_events
  where created_at >= now() - interval '30 days'
  order by session_id, created_at asc
),
converting_sessions as (
  select distinct session_id
  from public.website_events
  where event_name in ('download_click', 'app_store_click', 'copy_command')
    and created_at >= now() - interval '30 days'
)
select
  s.os,
  s.device,
  count(*) as sessions,
  count(c.session_id) as download_sessions,
  round(100.0 * count(c.session_id) / nullif(count(*), 0), 2) as conversion_pct
from session_os s
left join converting_sessions c on c.session_id = s.session_id
group by 1, 2
order by sessions desc;

-- Ensure views are never exposed to the public anon/authenticated roles.
revoke all on public.website_daily_summary from public, anon, authenticated;
revoke all on public.website_downloads_breakdown from public, anon, authenticated;
revoke all on public.website_top_pages from public, anon, authenticated;
revoke all on public.website_referrers from public, anon, authenticated;
revoke all on public.website_engagement from public, anon, authenticated;
revoke all on public.website_os_breakdown from public, anon, authenticated;
