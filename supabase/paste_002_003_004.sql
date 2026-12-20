-- GK Beauty Salon · 002 + 003 + 004 together (same as the 3 migration files, without comments).
-- Paste ALL into Supabase → SQL Editor → Run. Expected: Success. No rows returned

alter table public.booking_settings alter column max_active_per_phone set default 6;
update public.booking_settings set max_active_per_phone = 6 where id = 1 and max_active_per_phone = 3;

create or replace function public._visit_rows(p_items jsonb)
returns table (pos int, service_id bigint, option_id bigint, dur int, buffer_min int,
               price numeric, deposit numeric, service_name text, option_name text)
language sql stable
set search_path = ''
as $$
  select x.ord::int, s.id, o.id,
         coalesce(o.duration_min, s.duration_min),
         s.buffer_min,
         case when o.id is not null then o.price else s.price end,
         s.deposit, s.name, o.name
  from jsonb_array_elements(case when jsonb_typeof(p_items) = 'array' then p_items else '[]'::jsonb end)
       with ordinality as x(e, ord)
  join public.services s
    on s.id = case when (x.e->>'service_id') ~ '^\d{1,18}$' then (x.e->>'service_id')::bigint end
   and s.active
  left join public.service_options o
    on o.id = case when coalesce(x.e->>'variant_id', x.e->>'option_id') ~ '^\d{1,18}$'
                   then coalesce(x.e->>'variant_id', x.e->>'option_id')::bigint end
   and o.service_id = s.id and o.active
  where (o.id is not null) = exists (select 1 from public.service_options so
                                     where so.service_id = s.id and so.active)
  order by x.ord;
$$;

create or replace function public.visit_length(p_items jsonb)
returns int
language plpgsql stable security definer
set search_path = ''
as $$
declare v_n int; v_cnt int; v_dur int;
begin
  v_n := case when jsonb_typeof(p_items) = 'array' then jsonb_array_length(p_items) else 0 end;
  if v_n < 1 or v_n > 4 then return null; end if;
  select count(*), sum(r.dur) into v_cnt, v_dur from public._visit_rows(p_items) r;
  if v_cnt <> v_n then return null; end if;
  return v_dur;
end;
$$;

create or replace function public._free_grid(p_items jsonb, p_date date, p_staff_id bigint)
returns table (slot_start timestamptz, staff_id bigint, free boolean)
language plpgsql stable
set search_path = ''
as $$
declare
  v_set   public.booking_settings;
  v_n     int;
  v_cnt   int;
  v_dur   int;
  v_buf   int;
  v_today date := (now() at time zone 'Europe/Athens')::date;
begin
  select * into v_set from public.booking_settings where id = 1;
  if not found or not v_set.online_booking_open then return; end if;
  if p_date is null or p_date < v_today or p_date > v_today + v_set.max_days_ahead then return; end if;

  v_n := case when jsonb_typeof(p_items) = 'array' then jsonb_array_length(p_items) else 0 end;
  if v_n < 1 or v_n > 4 then return; end if;
  select count(*), sum(r.dur), (array_agg(r.buffer_min order by r.pos desc))[1]
    into v_cnt, v_dur, v_buf
  from public._visit_rows(p_items) r;
  if v_cnt <> v_n then return; end if;

  return query
  with svc as (
    select distinct r.service_id from public._visit_rows(p_items) r
  ),
  st as (   -- technicians who do ALL chosen services
    select s.id
    from public.staff s
    where s.active
      and (p_staff_id is null or s.id = p_staff_id)
      and not exists (
        select 1 from svc
        where exists (select 1 from public.staff_services x where x.service_id = svc.service_id)
          and not exists (select 1 from public.staff_services x
                          where x.service_id = svc.service_id and x.staff_id = s.id))
  ),
  iv as (
    select st.id as sid, i.starts_at as s, i.ends_at as e
    from st cross join lateral public._staff_intervals(st.id, p_date) i
  ),
  cand as (
    select distinct iv.sid, g as t
    from iv
    cross join lateral generate_series(iv.s, iv.e - make_interval(mins => v_dur),
                                       make_interval(mins => v_set.slot_step_min)) g
  )
  select c.t, c.sid,
         (c.t >= now() + make_interval(mins => v_set.min_notice_min)
          and not exists (
            select 1 from public.appointments a
            where a.staff_id = c.sid
              and a.status in ('pending','confirmed','completed')
              and a.block_range && tstzrange(c.t, c.t + make_interval(mins => v_dur + v_buf), '[)'))
          and not exists (
            select 1 from public.time_off o
            where (o.staff_id is null or o.staff_id = c.sid)
              and tstzrange(o.starts_at, o.ends_at, '[)') && tstzrange(c.t, c.t + make_interval(mins => v_dur), '[)')))
  from cand c;
end;
$$;

create or replace function public.get_available_slots(
  p_service_id bigint,
  p_date       date,
  p_staff_id   bigint default null,
  p_option_id  bigint default null
)
returns table (slot_start timestamptz, staff_id bigint)
language sql stable security definer
set search_path = ''
as $$
  select g.slot_start, g.staff_id
  from public._free_grid(jsonb_build_array(jsonb_build_object('service_id', p_service_id, 'variant_id', p_option_id)),
                         p_date, p_staff_id) g
  where g.free
  order by 1, 2;
$$;

create or replace function public.multi_available_slots(p_items jsonb, p_date date, p_staff_id bigint default null)
returns table (slot_start timestamptz, staff_id bigint)
language sql stable security definer
set search_path = ''
as $$
  select g.slot_start, g.staff_id
  from public._free_grid(p_items, p_date, p_staff_id) g
  where g.free
  order by 1, 2;
$$;

create or replace function public.get_slot_grid_multi(p_items jsonb, p_date date, p_staff_id bigint default null)
returns table (slot_start timestamptz, available boolean)
language sql stable security definer
set search_path = ''
as $$
  select g.slot_start, bool_or(g.free)
  from public._free_grid(p_items, p_date, p_staff_id) g
  group by g.slot_start
  order by 1;
$$;

create or replace function public.get_slot_grid(
  p_service_id bigint,
  p_date       date,
  p_staff_id   bigint default null,
  p_option_id  bigint default null
)
returns table (slot_start timestamptz, available boolean)
language sql stable security definer
set search_path = ''
as $$
  select * from public.get_slot_grid_multi(
    jsonb_build_array(jsonb_build_object('service_id', p_service_id, 'variant_id', p_option_id)),
    p_date, p_staff_id);
$$;

create or replace function public.get_available_days_multi(
  p_items    jsonb,
  p_from     date,
  p_to       date,
  p_staff_id bigint default null
)
returns table (day date)
language plpgsql stable security definer
set search_path = ''
as $$
declare
  v_set   public.booking_settings;
  v_today date := (now() at time zone 'Europe/Athens')::date;
  v_from  date;
  v_to    date;
begin
  select * into v_set from public.booking_settings where id = 1;
  if not found or not v_set.online_booking_open then return; end if;
  v_from := greatest(coalesce(p_from, v_today), v_today);
  v_to   := least(coalesce(p_to, v_from + 41), v_today + v_set.max_days_ahead, v_from + 62);
  return query
    select d::date
    from generate_series(v_from, v_to, interval '1 day') d
    where exists (select 1 from public._free_grid(p_items, d::date, p_staff_id) g where g.free)
    order by 1;
end;
$$;

create or replace function public.get_available_days(
  p_service_id bigint,
  p_from       date,
  p_to         date,
  p_staff_id   bigint default null,
  p_option_id  bigint default null
)
returns table (day date)
language sql stable security definer
set search_path = ''
as $$
  select * from public.get_available_days_multi(
    jsonb_build_array(jsonb_build_object('service_id', p_service_id, 'variant_id', p_option_id)),
    p_from, p_to, p_staff_id);
$$;

create or replace function public.request_appointments(
  p_items    jsonb,
  p_start    timestamptz,
  p_name     text,
  p_phone    text,
  p_email    text   default null,
  p_notes    text   default null,
  p_staff_id bigint default null,
  p_honeypot text   default null
)
returns jsonb
language plpgsql volatile security definer
set search_path = ''
as $$
declare
  v_set    public.booking_settings;
  v_n      int;
  v_cnt    int;
  v_day    date := (p_start at time zone 'Europe/Athens')::date;
  v_phone  text := public._norm_phone(p_phone);
  v_staff  bigint;
  v_status text;
  v_t      timestamptz := p_start;
  v_ids    bigint[] := '{}';
  v_id     bigint;
  r        record;
begin
  if coalesce(p_honeypot, '') <> '' then
    return jsonb_build_object('ok', true, 'status', 'confirmed');
  end if;

  perform pg_advisory_xact_lock(hashtext('gk_booking'));

  select * into v_set from public.booking_settings where id = 1;
  if not v_set.online_booking_open then
    raise exception 'Οι online κρατήσεις είναι κλειστές. Καλέστε μας στο %.', v_set.salon_phone;
  end if;

  if length(trim(coalesce(p_name, ''))) < 2 or length(p_name) > 80 then
    raise exception 'Γράψτε το ονοματεπώνυμό σας.';
  end if;
  if length(v_phone) < 10 or length(v_phone) > 15 then
    raise exception 'Γράψτε ένα σωστό τηλέφωνο.';
  end if;
  if p_email is not null and p_email <> '' and p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'Το email δεν είναι σωστό.';
  end if;
  if length(coalesce(p_notes, '')) > 500 then
    raise exception 'Οι σημειώσεις είναι πολύ μεγάλες.';
  end if;

  v_n := case when jsonb_typeof(p_items) = 'array' then jsonb_array_length(p_items) else 0 end;
  if v_n < 1 or v_n > 4 then raise exception 'Διαλέξτε 1 έως 4 υπηρεσίες.'; end if;
  select count(*) into v_cnt from public._visit_rows(p_items);
  if v_cnt <> v_n then raise exception 'Διαλέξτε υπηρεσία (και νούμερο, όπου χρειάζεται).'; end if;

  select g.staff_id into v_staff
  from public._free_grid(p_items, v_day, p_staff_id) g
  where g.free and g.slot_start = p_start
  order by (select count(*) from public.appointments a
            where a.staff_id = g.staff_id
              and a.status in ('pending','confirmed')
              and (a.starts_at at time zone 'Europe/Athens')::date = v_day),
           g.staff_id
  limit 1;
  if v_staff is null then
    raise exception 'Η ώρα αυτή δεν είναι πια διαθέσιμη. Διαλέξτε άλλη ώρα.';
  end if;

  if (select count(distinct (starts_at at time zone 'Europe/Athens')::date)
      from public.appointments
      where phone_norm = v_phone and source = 'online' and starts_at > now()
        and status in ('pending','confirmed')) >= v_set.max_active_per_phone then
    raise exception 'Έχετε ήδη αρκετά ενεργά ραντεβού. Καλέστε μας στο %.', v_set.salon_phone;
  end if;

  v_status := case when v_set.require_confirmation then 'pending' else 'confirmed' end;

  begin
    for r in select * from public._visit_rows(p_items) order by pos loop
      insert into public.appointments
        (service_id, option_id, staff_id, customer_name, phone, email, notes,
         starts_at, ends_at, buffer_min, status, source, price, deposit,
         service_name, option_name)
      values
        (r.service_id, r.option_id, v_staff, trim(p_name), trim(p_phone), nullif(trim(p_email), ''),
         nullif(trim(p_notes), ''), v_t, v_t + make_interval(mins => r.dur),
         case when r.pos = v_n then r.buffer_min else 0 end,
         v_status, 'online', r.price, r.deposit, r.service_name, r.option_name)
      returning id into v_id;
      v_ids := v_ids || v_id;
      v_t := v_t + make_interval(mins => r.dur);
    end loop;
  exception when exclusion_violation then
    raise exception 'Η ώρα αυτή μόλις κλείστηκε. Διαλέξτε άλλη ώρα.';
  end;

  return jsonb_build_object(
    'ok', true,
    'id', v_ids[1],
    'ids', to_jsonb(v_ids),
    'status', v_status,
    'starts_at', p_start,
    'ends_at', v_t,
    'staff_id', v_staff,
    'staff_name', (select name from public.staff where id = v_staff)
  );
end;
$$;

create or replace function public.request_appointment(
  p_service_id bigint,
  p_start      timestamptz,
  p_name       text,
  p_phone      text,
  p_email      text   default null,
  p_notes      text   default null,
  p_staff_id   bigint default null,
  p_option_id  bigint default null,
  p_honeypot   text   default null
)
returns jsonb
language sql volatile security definer
set search_path = ''
as $$
  select public.request_appointments(
    jsonb_build_array(jsonb_build_object('service_id', p_service_id, 'variant_id', p_option_id)),
    p_start, p_name, p_phone, p_email, p_notes, p_staff_id, p_honeypot);
$$;

create or replace function public.get_public_settings()
returns jsonb
language sql stable security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'online_booking_open', online_booking_open,
    'max_days_ahead', max_days_ahead,
    'slot_step_min', slot_step_min,
    'require_confirmation', require_confirmation,
    'salon_name', salon_name,
    'salon_phone', salon_phone)
  from public.booking_settings where id = 1;
$$;

revoke execute on function public._visit_rows(jsonb) from public, anon, authenticated;
revoke execute on function public._free_grid(jsonb, date, bigint) from public, anon, authenticated;

revoke execute on function public.visit_length(jsonb) from public;
revoke execute on function public.get_available_slots(bigint, date, bigint, bigint) from public;
revoke execute on function public.multi_available_slots(jsonb, date, bigint) from public;
revoke execute on function public.get_slot_grid(bigint, date, bigint, bigint) from public;
revoke execute on function public.get_slot_grid_multi(jsonb, date, bigint) from public;
revoke execute on function public.get_available_days(bigint, date, date, bigint, bigint) from public;
revoke execute on function public.get_available_days_multi(jsonb, date, date, bigint) from public;
revoke execute on function public.request_appointments(jsonb, timestamptz, text, text, text, text, bigint, text) from public;
revoke execute on function public.request_appointment(bigint, timestamptz, text, text, text, text, bigint, bigint, text) from public;
revoke execute on function public.get_public_settings() from public;

grant execute on function public.visit_length(jsonb) to anon, authenticated;
grant execute on function public.get_available_slots(bigint, date, bigint, bigint) to anon, authenticated;
grant execute on function public.multi_available_slots(jsonb, date, bigint) to anon, authenticated;
grant execute on function public.get_slot_grid(bigint, date, bigint, bigint) to anon, authenticated;
grant execute on function public.get_slot_grid_multi(jsonb, date, bigint) to anon, authenticated;
grant execute on function public.get_available_days(bigint, date, date, bigint, bigint) to anon, authenticated;
grant execute on function public.get_available_days_multi(jsonb, date, date, bigint) to anon, authenticated;
grant execute on function public.request_appointments(jsonb, timestamptz, text, text, text, text, bigint, text) to anon, authenticated;
grant execute on function public.request_appointment(bigint, timestamptz, text, text, text, text, bigint, bigint, text) to anon, authenticated;
grant execute on function public.get_public_settings() to anon, authenticated;

create extension if not exists pg_net with schema extensions;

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

create or replace function public._new_reply_code()
returns text
language sql volatile
set search_path = ''
as $$
  select substr(md5(gen_random_uuid()::text || gen_random_uuid()::text || clock_timestamp()::text), 1, 16);
$$;
revoke execute on function public._new_reply_code() from public, anon;
grant execute on function public._new_reply_code() to authenticated;

alter table public.appointments add column if not exists reply_code text;
alter table public.appointments add column if not exists customer_reply text;
alter table public.appointments add column if not exists customer_replied_at timestamptz;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'appointments_customer_reply_check') then
    alter table public.appointments
      add constraint appointments_customer_reply_check check (customer_reply in ('yes', 'no'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'appointments_reply_code_check') then
    alter table public.appointments
      add constraint appointments_reply_code_check check (reply_code ~ '^[0-9a-f]{16}$');
  end if;
end $$;

alter table public.appointments alter column reply_code set default public._new_reply_code();
update public.appointments set reply_code = public._new_reply_code() where reply_code is null;
create unique index if not exists appointments_reply_code_idx on public.appointments (reply_code);

create or replace function public._appointments_before()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.phone_norm  := public._norm_phone(new.phone);
  new.block_range := tstzrange(new.starts_at, new.ends_at + make_interval(mins => new.buffer_min), '[)');
  new.updated_at  := now();
  if new.reply_code is null then
    new.reply_code := public._new_reply_code();
  end if;
  if tg_op = 'UPDATE'
     and new.starts_at is distinct from old.starts_at
     and new.customer_reply is not distinct from old.customer_reply then
    new.customer_reply      := null;
    new.customer_replied_at := null;
  end if;
  if new.service_name is null and new.service_id is not null then
    select s.name into new.service_name from public.services s where s.id = new.service_id;
  end if;
  if new.option_name is null and new.option_id is not null then
    select o.name into new.option_name from public.service_options o where o.id = new.option_id;
  end if;
  return new;
end;
$$;

alter table public.booking_settings alter column sms_reminder set default
  'Γεια σου {όνομα}! Υπενθύμιση για το ραντεβού σου στο GK Beauty Salon: {ημέρα} στις {ώρα}, {υπηρεσία}. Θα έρθετε; Πατήστε για επιβεβαίωση ή ακύρωση: {σύνδεσμος}';
update public.booking_settings
set sms_reminder = 'Γεια σου {όνομα}! Υπενθύμιση για το ραντεβού σου στο GK Beauty Salon: {ημέρα} στις {ώρα}, {υπηρεσία}. Θα έρθετε; Πατήστε για επιβεβαίωση ή ακύρωση: {σύνδεσμος}'
where id = 1
  and sms_reminder = 'Γεια σου {όνομα}! Υπενθύμιση για το ραντεβού σου στο GK Beauty Salon: {ημέρα} στις {ώρα}, {υπηρεσία}. Σε περιμένουμε! Για αλλαγές: 2241132997';

create or replace function public.get_reply_appointment(p_code text)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  a      public.appointments;
  v_day  date;
  v_act  boolean;
  v_res  jsonb;
begin
  if p_code is null or p_code !~ '^[0-9a-f]{16}$' then return null; end if;
  select * into a from public.appointments where reply_code = p_code;
  if not found then return null; end if;
  v_day := (a.starts_at at time zone 'Europe/Athens')::date;
  v_act := a.status in ('pending', 'confirmed');

  select jsonb_build_object(
           'first_name', split_part(trim(a.customer_name), ' ', 1),
           'services', jsonb_agg(coalesce(x.service_name, 'Ραντεβού') || coalesce(' · ' || x.option_name, '') order by x.starts_at),
           'starts_at', min(x.starts_at),
           'ends_at', max(x.ends_at),
           'technician', (select split_part(trim(s.name), ' ', 1) from public.staff s where s.id = a.staff_id),
           'status', a.status,
           'reply', a.customer_reply,
           'is_past', a.starts_at <= now())
    into v_res
  from public.appointments x
  where x.phone_norm = a.phone_norm
    and (x.starts_at at time zone 'Europe/Athens')::date = v_day
    and (x.id = a.id
         or (v_act and x.status in ('pending', 'confirmed'))
         or (not v_act and x.customer_replied_at is not null
             and x.customer_replied_at = a.customer_replied_at));
  return v_res;
end;
$$;

create or replace function public.reply_to_appointment(p_code text, p_answer text)
returns jsonb
language plpgsql volatile security definer
set search_path = ''
as $$
declare
  a      public.appointments;
  v_day  date;
  v_svcs text;
  v_when text;
  v_names text[] := array['Δευτέρα','Τρίτη','Τετάρτη','Πέμπτη','Παρασκευή','Σάββατο','Κυριακή'];
  v_phone text;
begin
  if p_answer is null or p_answer not in ('yes', 'no') then
    raise exception 'Λάθος απάντηση.';
  end if;
  if p_code is null or p_code !~ '^[0-9a-f]{16}$' then
    raise exception 'Ο σύνδεσμος δεν είναι σωστός.';
  end if;
  select * into a from public.appointments where reply_code = p_code for update;
  if not found then raise exception 'Ο σύνδεσμος δεν είναι σωστός.'; end if;
  select salon_phone into v_phone from public.booking_settings where id = 1;
  if a.starts_at <= now() then
    raise exception 'Το ραντεβού αυτό έχει ήδη περάσει.';
  end if;
  if a.status not in ('pending', 'confirmed') then
    raise exception 'Το ραντεβού δεν είναι πια ενεργό. Για βοήθεια καλέστε μας στο %.', v_phone;
  end if;

  v_day := (a.starts_at at time zone 'Europe/Athens')::date;

  select string_agg(coalesce(x.service_name, 'Ραντεβού'), ' + ' order by x.starts_at)
    into v_svcs
  from public.appointments x
  where x.phone_norm = a.phone_norm
    and (x.starts_at at time zone 'Europe/Athens')::date = v_day
    and x.status in ('pending', 'confirmed') and x.starts_at > now();

  update public.appointments x
  set customer_reply      = p_answer,
      customer_replied_at = now(),
      status              = case when p_answer = 'no' then 'cancelled' else x.status end
  where x.phone_norm = a.phone_norm
    and (x.starts_at at time zone 'Europe/Athens')::date = v_day
    and x.status in ('pending', 'confirmed')
    and x.starts_at > now();

  v_when := v_names[extract(isodow from v_day)::int] || ' ' || to_char(v_day, 'DD/MM')
            || ' στις ' || to_char(a.starts_at at time zone 'Europe/Athens', 'HH24:MI');

  if to_regprocedure('public._push_owner(text,text,text)') is not null then
    perform public._push_owner(
      case when p_answer = 'yes' then '✅ Θα έρθει' else '❌ Ακύρωσε ραντεβού' end,
      split_part(trim(a.customer_name), ' ', 1) || ' · ' || v_when || E'\n' || coalesce(v_svcs, 'Ραντεβού')
        || case when p_answer = 'no' then E'\nΗ ώρα ελευθερώθηκε.' else '' end,
      '/admin/?appt=' || a.id);
  end if;

  return public.get_reply_appointment(p_code);
end;
$$;

revoke execute on function public.get_reply_appointment(text) from public;
revoke execute on function public.reply_to_appointment(text, text) from public;
grant execute on function public.get_reply_appointment(text) to anon, authenticated;
grant execute on function public.reply_to_appointment(text, text) to anon, authenticated;
