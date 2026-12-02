-- 159 — La pantalla del gym: las demostraciones solo cuando se van a ver (docs/PANTALLA_GYM.md).
--
-- La 158 manda en gym_screen_state las demostraciones de cada ejercicio de quien transmite,
-- y la tele solo las usa cuando esa persona está sola en pantalla. Medido en producción el
-- 1 dic 2026: con cuatro personas transmitiendo, gym_screen_state tardaba ~250 ms (20 ms sin
-- nadie), y la tele la pide con cada serie de cualquiera. Ahora el servidor hace la misma cuenta
-- que la tele —cuántas personas salen ahora en pantalla— y solo arma las demostraciones si es una.

begin;

create or replace function public.gym_screen_state(p_screen text, p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_screen public.gym_screens%rowtype;
  v_now    timestamptz := now();
  v_today  date := (now() at time zone 'America/Mazatlan')::date;
  v_people jsonb;
  v_hidden integer;
begin
  select * into v_screen from public.gym_screens where id = p_screen;
  if not found or p_key is null or v_screen.access_key <> p_key then
    return jsonb_build_object('ok', false, 'error', 'KEY', 'now', v_now);
  end if;

  if v_screen.mode = 'off' then
    return jsonb_build_object('ok', true, 'mode', 'off', 'name', v_screen.name, 'lang', v_screen.lang,
      'now', v_now, 'today', v_today, 'people', '[]'::jsonb, 'hidden_now', 0);
  end if;

  with att as (
    select b.user_id, b.ds, b.start_idx, b.slots_used
    from public.bookings b
    where b.ds = v_today and b.status <> 'cancelled'
    union all
    select g.guest_user_id, b.ds, b.start_idx, b.slots_used
    from public.booking_guest_passes g
    join public.bookings b on b.id = g.booking_id
    where b.ds = v_today and b.status <> 'cancelled' and g.status = 'active'
  ), win as (
    select a.user_id,
           public.habit_slot_start(a.ds, a.start_idx) as start_at,
           public.habit_slot_start(a.ds, a.start_idx + greatest(coalesce(a.slots_used, 3), 1)) as end_at
    from att a
    where a.user_id is not null
    union all
    -- Quien transmite sin reserva (un admin) también está en el gym mientras transmite.
    select c.user_id, c.started_at, c.expires_at
    from public.gym_screen_casts c
    where c.screen_id = p_screen and c.expires_at > v_now and v_screen.casting
  ), cur as (
    select distinct on (w.user_id) w.user_id, w.start_at, w.end_at
    from win w
    where w.end_at > v_now
    order by w.user_id, w.start_at
  ), vis as (
    select c.*,
           cs.user_id is not null as casting,
           -- Transmitir enseña la rutina aunque la preferencia de Perfil diga otra cosa.
           case when cs.user_id is not null then 'routine' else coalesce(p.visibility, 'hidden') end as visibility,
           cs.focus_key, cs.focus_idx, cs.rest_end_at, cs.rest_frozen_s, cs.rest_total_s,
           cs.paused as cast_paused, cs.updated_at as cast_updated_at, cs.schedule_id as cast_schedule
    from cur c
    left join public.gym_screen_prefs p on p.user_id = c.user_id
    left join public.gym_screen_casts cs
      on cs.user_id = c.user_id and cs.screen_id = p_screen and cs.expires_at > v_now and v_screen.casting
  ), shown as (
    -- Cuántos salen ahora en la tele: la misma cuenta con que la tele decide si quien transmite
    -- está sola (en el gym desde 10 min antes de su reserva, y sin «no aparecer»).
    select v.*, count(*) filter (where v.visibility <> 'hidden' and v_now >= v.start_at - interval '10 minutes') over () as shown_now
    from vis v
  )
  select
    count(*) filter (where v.visibility = 'hidden' and v_now >= v.start_at - interval '10 minutes'),
    coalesce(jsonb_agg(jsonb_build_object(
      'key', left(md5(v.user_id::text || v_today::text), 12),
      'name', public.gym_screen_short_name(pr.name),
      'start_at', v.start_at,
      'end_at', v.end_at,
      'visibility', v.visibility,
      'routine', case when v.visibility = 'routine' then public.gym_screen_routine(v.user_id, v_today) end,
      'live', case when v.casting then jsonb_build_object(
        'focus_key', v.focus_key, 'focus_idx', v.focus_idx,
        'rest_end_at', v.rest_end_at, 'rest_frozen_s', v.rest_frozen_s, 'rest_total_s', v.rest_total_s,
        'paused', v.cast_paused, 'updated_at', v.cast_updated_at) end,
      -- Las demostraciones solo cuando la tele va a enseñar su rutina en grande: transmite y es
      -- la única persona en pantalla (159). Con cuatro transmitiendo costaban ~250 ms por aviso.
      'media', case when v.casting and v.shown_now = 1 and v_now >= v.start_at - interval '10 minutes'
                    then public.gym_screen_cast_media(v.cast_schedule) end
    ) order by v.casting desc, v.start_at, pr.name) filter (where v.visibility <> 'hidden'), '[]'::jsonb)
  into v_hidden, v_people
  from shown v
  join public.profiles pr on pr.id = v.user_id;

  return jsonb_build_object('ok', true, 'mode', v_screen.mode, 'name', v_screen.name, 'lang', v_screen.lang,
    'casting', v_screen.casting, 'now', v_now, 'today', v_today, 'people', v_people,
    'hidden_now', coalesce(v_hidden, 0));
end;
$$;

revoke all on function public.gym_screen_state(text, text) from public, anon, authenticated;
grant execute on function public.gym_screen_state(text, text) to anon, authenticated;

commit;
