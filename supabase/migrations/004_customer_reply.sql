-- =====================================================================
-- GK Beauty Salon · 004 · Customer reply link in the reminder SMS
--   · appointments.reply_code (16 random hex characters, unique)
--   · appointments.customer_reply ('yes' / 'no') + customer_replied_at
--   · public page /r/<code>: "✅ Ναι, θα έρθω" / "❌ Δεν μπορώ, ακύρωση"
--   · 'no' cancels that customer's visit of that day → the times are free
--     on the website again, and the owner gets a notification.
--   · Changing the time of an appointment clears the answer.
-- Run AFTER 003 (for the notification). Paste the WHOLE file into
-- Supabase → SQL Editor → Run. Safe to run again.
-- Expected result: "Success. No rows returned"
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Columns
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 2. Before-write trigger (same as before + reply code + clear the
--    answer when the time changes). The duration the owner sets is kept.
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 3. Reminder SMS: default text ends with the link
-- ---------------------------------------------------------------------
alter table public.booking_settings alter column sms_reminder set default
  'Γεια σου {όνομα}! Υπενθύμιση για το ραντεβού σου στο GK Beauty Salon: {ημέρα} στις {ώρα}, {υπηρεσία}. Θα έρθετε; Πατήστε για επιβεβαίωση ή ακύρωση: {σύνδεσμος}';
update public.booking_settings
set sms_reminder = 'Γεια σου {όνομα}! Υπενθύμιση για το ραντεβού σου στο GK Beauty Salon: {ημέρα} στις {ώρα}, {υπηρεσία}. Θα έρθετε; Πατήστε για επιβεβαίωση ή ακύρωση: {σύνδεσμος}'
where id = 1
  and sms_reminder = 'Γεια σου {όνομα}! Υπενθύμιση για το ραντεβού σου στο GK Beauty Salon: {ημέρα} στις {ώρα}, {υπηρεσία}. Σε περιμένουμε! Για αλλαγές: 2241132997';

-- ---------------------------------------------------------------------
-- 4. Public page functions (only what the page needs, nothing else)
-- ---------------------------------------------------------------------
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

  -- the answer counts for all her active appointments of that day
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
