-- 158 — La pantalla del gym: la rutina de quien transmite, en grande (docs/PANTALLA_GYM.md).
--
-- Joseph, 1 dic 2026: un socio con su reserva corriendo elige qué rutina sale en la pantalla.
-- Si está sola en el gym, su rutina ocupa toda la tele como la rutina del día —cada ejercicio
-- en su cuadro con su demostración— y encima lo que lleva: el ejercicio de ahora resaltado, lo
-- hecho palomeado y su descanso. Con más gente en pantalla, cada quien en su tarjeta en vivo.
--
-- Elegir la rutina es empezar el entreno con ella (el teléfono), así que aquí no hay tabla
-- nueva: lo único que la tele no tenía son las demostraciones de esos ejercicios. La 152 las
-- quita a propósito (gym_screen_trim) y solo hacen falta para quien transmite, así que
-- gym_screen_state las manda solo en esas filas, en 'media': {ex_key: [candidatas]}.
--
-- Las candidatas se ordenan con la misma regla que la rutina del día (156), que ahora vive en
-- una sola función, gym_screen_media(ejercicio), y la usan las dos.

begin;

-- Las candidatas a demostración de un ejercicio, en orden. La tele toma la primera que sabe
-- enseñar (HabitScreen.pickMedia).
create or replace function public.gym_screen_media(p_ex jsonb)
returns jsonb
language sql
stable
set search_path = public
as $$
  select coalesce(jsonb_agg(u order by rk), '[]'::jsonb) from (
    -- 1) la animación o el GIF del propio ejercicio en el catálogo
    select c.animation_url as u, 1 as rk from public.exercise_catalog c
      where c.id::text = (p_ex->>'catalogId') and c.animation_url is not null
    union all
    select c.video_url, 2 from public.exercise_catalog c
      where c.id::text = (p_ex->>'catalogId') and c.video_url ~* '\.(gif|mp4|webm|webp)(\?|$)'
    union all
    -- 2) un GIF de otra fila del catálogo con el mismo nombre o alias
    select g.video_url, 3 from (
      select c2.video_url from public.exercise_catalog c2
      where c2.is_active and c2.video_url ~* '\.(gif|mp4|webm|webp)(\?|$)'
        and (public.gym_screen_norm(c2.name) = public.gym_screen_norm(p_ex->>'name')
          or exists (select 1 from unnest(coalesce(c2.aliases, '{}')) a
                     where public.gym_screen_norm(a) = public.gym_screen_norm(p_ex->>'name')))
      order by c2.name limit 1) g
    union all
    -- 3) los videos del gym: los del ejercicio en la rutina y el de su fila del catálogo
    select v->>'url', 4 from jsonb_array_elements(
        case when jsonb_typeof(p_ex->'videos') = 'array' then p_ex->'videos' else '[]'::jsonb end) v
      where coalesce(v->>'url', '') <> ''
    union all
    select x, 5 from unnest(array[p_ex->>'videoUrl', p_ex->>'video_url', p_ex->>'video', p_ex->>'driveUrl']) x
      where coalesce(x, '') <> ''
    union all
    select c.video_url, 6 from public.exercise_catalog c
      where c.id::text = (p_ex->>'catalogId') and coalesce(c.video_url, '') <> ''
  ) m;
$$;

-- Las demostraciones de los ejercicios de un entreno, por la misma llave que usa la tele para
-- armarlo (HabitScreen.effectiveExercises): el id del ejercicio en la rutina —o
-- «<rutina>_idx_<n>» si no trae— y el ex_key de lo cambiado o agregado hoy.
create or replace function public.gym_screen_cast_media(p_schedule uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_row  public.coaching_schedule%rowtype;
  v_base jsonb;
  v_out  jsonb := '{}'::jsonb;
begin
  select * into v_row from public.coaching_schedule where id = p_schedule;
  if not found then return v_out; end if;
  v_base := case
    when jsonb_array_length(coalesce(v_row.exercise_snapshot, '[]'::jsonb)) > 0 then v_row.exercise_snapshot
    else (select b.exercises from public.boards b where b.id = v_row.board_id) end;

  select coalesce(jsonb_object_agg(k, m), '{}'::jsonb) into v_out
  from (
    select coalesce(nullif(e->>'id', ''), coalesce(v_row.board_id::text, 'null') || '_idx_' || (o - 1)) as k,
           public.gym_screen_media(e) as m
    from jsonb_array_elements(case when jsonb_typeof(v_base) = 'array' then v_base else '[]'::jsonb end)
         with ordinality as t(e, o)
    where jsonb_typeof(e) = 'object'
    union all
    select e->>'ex_key', public.gym_screen_media(e)
    from jsonb_array_elements(case when jsonb_typeof(v_row.session_exercises) = 'array'
                                   then v_row.session_exercises else '[]'::jsonb end) e
    where jsonb_typeof(e) = 'object' and coalesce(e->>'ex_key', '') <> '' and coalesce(e->>'removed', '') <> 'true'
  ) x
  where jsonb_array_length(m) > 0;
  return v_out;
end;
$$;

create or replace function public.gym_screen_daily(p_screen text, p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_screen public.gym_screens%rowtype;
  v_board  public.boards%rowtype;
  v_id     uuid;
  v_ex     jsonb;
begin
  select * into v_screen from public.gym_screens where id = p_screen;
  if not found or p_key is null or v_screen.access_key <> p_key then
    return jsonb_build_object('ok', false, 'error', 'KEY');
  end if;
  v_id := public.gym_screen_daily_board(p_screen);
  if v_id is null then return jsonb_build_object('ok', true, 'board', null); end if;
  select * into v_board from public.boards where id = v_id;

  select coalesce(jsonb_agg(jsonb_build_object(
      'name', e->>'name',
      'sets', e->'sets', 'reps', e->'reps', 'repsType', e->'repsType', 'rest', e->'rest',
      'media', public.gym_screen_media(e)
    ) order by t.o), '[]'::jsonb)
  into v_ex
  from jsonb_array_elements(case when jsonb_typeof(v_board.exercises) = 'array' then v_board.exercises else '[]'::jsonb end)
       with ordinality as t(e, o)
  where jsonb_typeof(t.e) = 'object' and coalesce(t.e->>'name', '') <> '';

  return jsonb_build_object('ok', true, 'fixed', v_screen.daily_board_id is not null,
    'board', jsonb_build_object('id', v_board.id, 'title', v_board.name, 'color', v_board.color,
      'exercises', v_ex));
end;
$$;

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
      -- La demostración de cada ejercicio, solo de quien transmite (158): si está sola en el
      -- gym, la tele enseña su rutina en grande, cuadro por cuadro, como la rutina del día.
      'media', case when v.casting then public.gym_screen_cast_media(v.cast_schedule) end
    ) order by v.casting desc, v.start_at, pr.name) filter (where v.visibility <> 'hidden'), '[]'::jsonb)
  into v_hidden, v_people
  from vis v
  join public.profiles pr on pr.id = v.user_id;

  return jsonb_build_object('ok', true, 'mode', v_screen.mode, 'name', v_screen.name, 'lang', v_screen.lang,
    'casting', v_screen.casting, 'now', v_now, 'today', v_today, 'people', v_people,
    'hidden_now', coalesce(v_hidden, 0));
end;
$$;

revoke all on function public.gym_screen_media(jsonb) from public, anon, authenticated;
revoke all on function public.gym_screen_cast_media(uuid) from public, anon, authenticated;
revoke all on function public.gym_screen_daily(text, text) from public, anon, authenticated;
revoke all on function public.gym_screen_state(text, text) from public, anon, authenticated;

grant execute on function public.gym_screen_daily(text, text) to anon, authenticated;
grant execute on function public.gym_screen_state(text, text) to anon, authenticated;

commit;
