-- =====================================================================
-- GK Beauty Salon · 003 · Notifications to the owner (Web Push)
--   · salon_private      : site address + VAPID keys (owner only)
--   · push_subscriptions : the owner's phones/computers (owner only)
--   · new ONLINE booking → database calls https://<site>/api/push (pg_net)
--     A failed notification never stops a booking.
-- Paste the WHOLE file into Supabase → SQL Editor → Run.
-- Safe to run again. Expected result: "Success. No rows returned"
-- =====================================================================

create extension if not exists pg_net with schema extensions;

-- ---------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------
create table if not exists public.salon_private (
  id            int primary key default 1 check (id = 1),
  site_url      text not null default 'https://gk-nails.pages.dev'
                check (site_url ~ '^https://[a-z0-9.-]+(:[0-9]+)?/?$'),
  vapid_public  text,
  vapid_private jsonb,
  vapid_subject text not null default 'https://gk-nails.pages.dev',
  updated_at    timestamptz not null default now()
);
insert into public.salon_private (id) values (1) on conflict do nothing;

create table if not exists public.push_subscriptions (
  id         bigint generated always as identity primary key,
  endpoint   text not null unique check (endpoint ~ '^https://' and length(endpoint) < 1000),
  p256dh     text not null check (length(p256dh) < 200),
  auth       text not null check (length(auth) < 100),
  user_agent text,
  created_at timestamptz not null default now()
);

alter table public.salon_private      enable row level security;
alter table public.push_subscriptions enable row level security;

drop policy if exists admin_all on public.salon_private;
create policy admin_all on public.salon_private for all to authenticated
  using (public.is_salon_admin()) with check (public.is_salon_admin());
drop policy if exists admin_all on public.push_subscriptions;
create policy admin_all on public.push_subscriptions for all to authenticated
  using (public.is_salon_admin()) with check (public.is_salon_admin());

revoke all on public.salon_private, public.push_subscriptions from anon;
grant select, insert, update, delete on public.salon_private, public.push_subscriptions to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- ---------------------------------------------------------------------
-- 2. Send a notification to the owner's devices (never raises an error)
-- ---------------------------------------------------------------------
create or replace function public._push_owner(p_title text, p_body text, p_url text)
returns void
language plpgsql volatile security definer
set search_path = ''
as $$
declare
  v    public.salon_private;
  subs jsonb;
begin
  select * into v from public.salon_private where id = 1;
  if not found or v.vapid_public is null or v.vapid_private is null then return; end if;

  select jsonb_agg(jsonb_build_object('endpoint', s.endpoint,
                                      'keys', jsonb_build_object('p256dh', s.p256dh, 'auth', s.auth)))
    into subs
  from (select * from public.push_subscriptions order by created_at desc limit 10) s;
  if subs is null then return; end if;

  perform net.http_post(
    url     := rtrim(v.site_url, '/') || '/api/push',
    body    := jsonb_build_object(
                 'vapid', jsonb_build_object('publicKey', v.vapid_public,
                                             'privateKey', v.vapid_private,
                                             'subject', v.vapid_subject),
                 'subscriptions', subs,
                 'payload', jsonb_build_object('title', p_title, 'body', p_body, 'url', p_url)),
    headers := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 10000);
exception when others then
  raise warning 'GK push failed: %', sqlerrm;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. New ONLINE booking → one notification per visit.
--    Runs at the end of the booking transaction, so a visit with several
--    services sends ONE message with all of them.
-- ---------------------------------------------------------------------
create or replace function public._notify_new_online()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_day   date;
  v_svcs  text;
  v_staff text;
  v_names text[] := array['Δευτέρα','Τρίτη','Τετάρτη','Πέμπτη','Παρασκευή','Σάββατο','Κυριακή'];
begin
  if new.source is distinct from 'online' then return null; end if;
  -- only the first service of the visit sends the message
  if exists (select 1 from public.appointments a
             where a.phone_norm = new.phone_norm and a.created_at = new.created_at
               and a.source = 'online' and a.id <> new.id
               and (a.starts_at < new.starts_at or (a.starts_at = new.starts_at and a.id < new.id))) then
    return null;
  end if;

  select string_agg(coalesce(a.service_name, 'Ραντεβού') || coalesce(' · ' || a.option_name, ''), ' + ' order by a.starts_at)
    into v_svcs
  from public.appointments a
  where a.phone_norm = new.phone_norm and a.created_at = new.created_at and a.source = 'online';

  select s.name into v_staff from public.staff s where s.id = new.staff_id;
  v_day := (new.starts_at at time zone 'Europe/Athens')::date;

  perform public._push_owner(
    case when new.status = 'pending' then '⏳ Νέο online ραντεβού (θέλει έγκριση)' else '📅 Νέο online ραντεβού' end,
    v_names[extract(isodow from v_day)::int] || ' ' || to_char(v_day, 'DD/MM')
      || ' στις ' || to_char(new.starts_at at time zone 'Europe/Athens', 'HH24:MI') || E'\n'
      || coalesce(v_svcs, 'Ραντεβού')
      || coalesce(' · με ' || v_staff, '') || E'\n'
      || 'Πελάτισσα: ' || split_part(trim(new.customer_name), ' ', 1),
    '/admin/?appt=' || new.id);
  return null;
exception when others then
  raise warning 'GK notify failed: %', sqlerrm;
  return null;
end;
$$;

drop trigger if exists gk_notify_online on public.appointments;
create constraint trigger gk_notify_online
after insert on public.appointments
deferrable initially deferred
for each row execute function public._notify_new_online();

revoke execute on function public._push_owner(text, text, text) from public, anon, authenticated;
revoke execute on function public._notify_new_online() from public, anon, authenticated;
