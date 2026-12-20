-- =====================================================================
-- GK Beauty Salon · 002 · Website booking v2
--   · day picker   : get_available_days / get_available_days_multi
--   · times grid   : get_slot_grid / get_slot_grid_multi (free + taken)
--   · several services in one visit, one technician, back to back:
--                    visit_length, multi_available_slots, request_appointments
--   · per-phone limit counts only ONLINE bookings (default 6)
-- Paste the WHOLE file into Supabase → SQL Editor → Run.
-- Safe to run again. Existing bookings are not touched.
-- Expected result: "Success. No rows returned"
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Settings: max online bookings per phone = 6
-- ---------------------------------------------------------------------
alter table public.booking_settings alter column max_active_per_phone set default 6;
update public.booking_settings set max_active_per_phone = 6 where id = 1 and max_active_per_phone = 3;

-- ---------------------------------------------------------------------
-- 2. A "visit" = JSON list of 1–4 services:
--    [{"service_id": 1, "variant_id": null}, {"service_id": 3}]
--    variant_id = the option (e.g. Νούμερο 2). Returns only valid rows.
-- ---------------------------------------------------------------------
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

-- Total minutes of a visit (sum of the services). NULL if the list is not valid.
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

-- ---------------------------------------------------------------------
-- 3. The one place that decides availability (website rules).
--    Every candidate time of the day, per technician, free true/false.
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 4. Public functions (website). All read the same _free_grid,
--    so the free times always match exactly.
-- ---------------------------------------------------------------------

-- Same name and result as before (old website code keeps working).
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

-- ---------------------------------------------------------------------
-- 5. Booking: one or more services, all-or-nothing, one technician,
--    back to back. Same rules + the same lock as before.
-- ---------------------------------------------------------------------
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
  -- Spam bots fill the hidden field: pretend success, save nothing.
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

  -- The time must be free (same rules as the website), least busy technician first.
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

  -- Only ONLINE visits count (bookings the owner adds by phone don't).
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

-- The old single-service function now uses the same code (same answer shape).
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

-- Website: public settings (never customer data).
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

-- ---------------------------------------------------------------------
-- 6. Permissions: internal helpers private, public functions for anon.
-- ---------------------------------------------------------------------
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
