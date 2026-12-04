-- 164 · Reservas sin reglas para el equipo (3 dic 2026)
--
-- Joseph: David, Arturo Román y él reservan sin límite. Sus cuentas de admin
-- entran al panel de Admin y no a Reservar, así que esto es para sus cuentas
-- de SOCIO (con las que reservan):
--   DAVID ROJO       davidrojosuna@icloud.com
--   Arturo Román C   roman_arturo@hotmail.com
--   Joseph Pelayo    josephdpelayo@gmail.com
--
-- Dos cosas:
--  1. Mensualidad ilimitada de cortesía sin vencimiento práctico (im, 999,
--     hasta 2038, plan_is_courtesy para que no cuente como socio que paga).
--  2. profiles.booking_unrestricted: book_my_slot no les pide una reserva por
--     día ni los 7 días de anticipación, y cancel_my_booking no les pide las
--     12 h / 2 h. Lo que sigue igual para ellos: el cupo de 4 y los bloqueos
--     (es el espacio de los demás), no reservar en el pasado y no encimar dos
--     reservas propias (no se puede estar en dos horarios a la vez).
--
-- La regla vive dos veces, como todas las de reservas: aquí decide, y en
-- app.html (canStartAt / canCancelBk / maxBookableDS) avisa.

alter table public.profiles
  add column if not exists booking_unrestricted boolean not null default false;

comment on column public.profiles.booking_unrestricted is
  'Reserva sin una-por-día, sin los 7 días de anticipación y sin la ventana de cancelación (164). Solo admin/servidor.';

-- El socio no se lo puede poner: mismo guardia que credits/plan_*.
create or replace function public.guard_profile_billing()
 returns trigger
 language plpgsql
 set search_path to 'public'
as $function$
begin
  if current_user not in ('authenticated', 'anon') then return new; end if;
  if public.is_habit_admin() then return new; end if;

  if tg_op = 'INSERT' then
    if coalesce(new.credits, 0) <> 0 or new.plan_id is not null or new.plan_type is not null
       or new.plan_expiry is not null or coalesce(new.plan_is_courtesy, false)
       or coalesce(new.booking_unrestricted, false) then
      raise exception 'billing fields can only be set by the server';
    end if;
    return new;
  end if;

  if new.credits is distinct from old.credits
     or new.plan_id is distinct from old.plan_id
     or new.plan_type is distinct from old.plan_type
     or new.plan_expiry is distinct from old.plan_expiry
     or new.plan_is_courtesy is distinct from old.plan_is_courtesy
     or new.booking_unrestricted is distinct from old.booking_unrestricted then
    raise exception 'billing fields can only be changed by the server or an administrator';
  end if;
  return new;
end;
$function$;

-- book_my_slot: igual que en producción salvo ONE_PER_DAY y BOOKING_TOO_FAR.
create or replace function public.book_my_slot(p_ds date, p_start_idx integer, p_slots_used integer default 3)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  c_cap constant integer := 4;
  c_advance_days constant integer := 7;
  v_uid uuid := auth.uid();
  v_profile public.profiles%rowtype;
  v_unlimited boolean;
  v_free boolean;
  v_group boolean;
  v_today date;
  v_now_slot timestamptz;
  v_start timestamptz;
  v_end timestamptz;
  v_state record;
  v_min_free integer := c_cap;
  v_spots integer;
  v_booking public.bookings%rowtype;
  v_credits integer;
  i integer;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if p_ds is null or p_start_idx is null or p_start_idx < 0 or p_start_idx > 47
     or p_slots_used is null or p_slots_used not in (2, 3) then
    raise exception 'BOOKING_INVALID';
  end if;

  select * into v_profile from public.profiles where id = v_uid for update;
  if not found then raise exception 'PROFILE_NOT_FOUND'; end if;
  v_free := coalesce(v_profile.booking_unrestricted, false);

  v_unlimited := v_free or coalesce(v_profile.credits, 0) >= 999
    or coalesce(v_profile.plan_id in ('im', 'gm'), false);
  if not v_unlimited and coalesce(v_profile.credits, 0) <= 0 then
    raise exception 'NO_CREDITS';
  end if;
  if not v_free and v_profile.plan_expiry is not null and v_profile.plan_expiry < now() then
    raise exception 'PLAN_EXPIRED';
  end if;
  if not v_free and v_profile.plan_expiry is not null
     and p_ds > (v_profile.plan_expiry at time zone 'America/Mazatlan')::date then
    raise exception 'PLAN_ENDS_BEFORE';
  end if;

  v_today := (now() at time zone 'UTC' - interval '7 hours')::date;
  v_now_slot := public.habit_slot_start(v_today,
    floor(extract(epoch from now() - public.habit_slot_start(v_today, 0)) / 1800)::integer);
  v_start := public.habit_slot_start(p_ds, p_start_idx);
  v_end := public.habit_slot_start(p_ds, p_start_idx + p_slots_used);
  if v_start < v_now_slot then raise exception 'BOOKING_PAST'; end if;
  if not v_free and p_ds > v_today + c_advance_days then raise exception 'BOOKING_TOO_FAR'; end if;

  perform pg_advisory_xact_lock(hashtext('habit_booking_day'), hashtext(p_ds::text));
  if p_start_idx + p_slots_used > 48 then
    perform pg_advisory_xact_lock(hashtext('habit_booking_day'), hashtext((p_ds + 1)::text));
  end if;

  if not v_free and exists(
    select 1 from public.bookings
    where user_id = v_uid and status = 'active' and ds = p_ds
  ) then
    raise exception 'ONE_PER_DAY';
  end if;
  if exists(
    select 1 from public.bookings b
    where b.user_id = v_uid and b.status = 'active'
      and b.ds between p_ds - 1 and p_ds + 1
      and public.habit_slot_start(b.ds, b.start_idx) < v_end
      and v_start < public.habit_slot_start(b.ds, b.start_idx + coalesce(b.slots_used, 3))
  ) then
    raise exception 'OVERLAP';
  end if;

  v_group := coalesce(v_profile.plan_type = 'grupal', false);
  for i in 0 .. p_slots_used - 1 loop
    select * into v_state
    from public.habit_slot_state(p_ds + ((p_start_idx + i) / 48), (p_start_idx + i) % 48, null);
    if v_state.closed then raise exception 'SLOT_BLOCKED'; end if;
    if c_cap - v_state.taken < 1 then raise exception 'SLOT_FULL'; end if;
    v_min_free := least(v_min_free, c_cap - v_state.taken);
  end loop;
  v_spots := case when v_group then v_min_free else 1 end;

  insert into public.bookings
    (user_id, ds, start_idx, slots_used, is_group, grupal_spots, time_str, dur_min, status, credit_charged)
  values
    (v_uid, p_ds, p_start_idx, p_slots_used, v_group, v_spots,
     public.habit_fmt_slot(p_start_idx) || ' - ' || public.habit_fmt_slot(p_start_idx + p_slots_used),
     p_slots_used * 30, 'active', not v_unlimited)
  returning * into v_booking;

  delete from public.slot_occupancy o
  using public.bookings b
  where b.id = o.booking_id and b.status <> 'active' and o.user_id = v_uid
    and (o.ds, o.slot_idx) in (
      select p_ds + ((p_start_idx + g) / 48), (p_start_idx + g) % 48
      from generate_series(0, p_slots_used - 1) g
    );

  insert into public.slot_occupancy (ds, slot_idx, user_id, booking_id, is_group, spot)
  select p_ds + ((p_start_idx + g) / 48), (p_start_idx + g) % 48, v_uid, v_booking.id, v_group,
         case when v_group then v_spots end
  from generate_series(0, p_slots_used - 1) g;

  if v_unlimited then
    v_credits := v_profile.credits;
  else
    update public.profiles set credits = credits - 1
    where id = v_uid
    returning credits into v_credits;
  end if;

  return jsonb_build_object('booking', to_jsonb(v_booking), 'credits', v_credits);
end;
$function$;

-- cancel_my_booking: igual que en producción (162) salvo la ventana 12 h / 2 h.
create or replace function public.cancel_my_booking(p_booking_id uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_uid uuid := auth.uid();
  v_booking public.bookings%rowtype;
  v_profile public.profiles%rowtype;
  v_start timestamptz;
  v_unlimited boolean;
  v_refund boolean;
  v_credits integer;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;

  select * into v_booking from public.bookings where id = p_booking_id for update;
  if not found or v_booking.user_id <> v_uid then raise exception 'BOOKING_NOT_FOUND'; end if;
  if v_booking.status <> 'active' then raise exception 'BOOKING_NOT_ACTIVE'; end if;

  select * into v_profile from public.profiles where id = v_uid for update;

  v_start := public.habit_slot_start(v_booking.ds, v_booking.start_idx);
  if v_start <= now() then raise exception 'BOOKING_STARTED'; end if;
  if not coalesce(v_profile.booking_unrestricted, false)
     and v_start - now() < interval '12 hours'
     and now() - v_booking.created_at > interval '2 hours' then
    raise exception 'CANCEL_WINDOW_CLOSED';
  end if;

  if coalesce(v_booking.coach_david, false) then
    v_refund := coalesce(v_booking.david_credits_used, 0) > 0
      or exists (select 1 from public.david_pilot_holds h
                 where h.booking_id = v_booking.id
                   and h.stripe_id is not null and not h.rejected);

    perform pg_advisory_xact_lock(hashtext('habit_booking_day'), hashtext(v_booking.ds::text));
    update public.bookings set status = 'cancelled' where id = v_booking.id;
    delete from public.slot_occupancy where booking_id = v_booking.id;

    if coalesce(v_booking.david_credits_used, 0) = 0 and v_refund then
      update public.profiles set credits = credits + 1
      where id = v_uid and coalesce(credits, 0) < 999;
    end if;

    select credits into v_credits from public.profiles where id = v_uid;
    return jsonb_build_object('credits', v_credits, 'refunded', v_refund);
  end if;

  v_unlimited := coalesce(v_profile.credits, 0) >= 999
    or coalesce(v_profile.plan_id in ('im', 'gm'), false);
  v_refund := not v_unlimited and coalesce(v_booking.credit_charged, true);

  update public.bookings set status = 'cancelled' where id = v_booking.id;
  delete from public.slot_occupancy where booking_id = v_booking.id;

  if v_refund then
    update public.profiles set credits = credits + 1
    where id = v_uid
    returning credits into v_credits;
  else
    v_credits := v_profile.credits;
  end if;

  return jsonb_build_object('credits', v_credits, 'refunded', v_refund);
end;
$function$;

-- Los tres. Por correo, no por id: así se lee qué cuentas son.
update public.profiles p
set booking_unrestricted = true,
    plan_id = 'im',
    plan_type = 'individual',
    credits = 999,
    plan_expiry = greatest(coalesce(p.plan_expiry, '2038-09-16 06:59:59+00'), '2038-09-16 06:59:59+00'),
    plan_is_courtesy = true
from auth.users u
where u.id = p.id
  and lower(u.email) in ('davidrojosuna@icloud.com', 'roman_arturo@hotmail.com', 'josephdpelayo@gmail.com');
