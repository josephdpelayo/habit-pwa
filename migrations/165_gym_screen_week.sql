-- 165 — La pantalla del gym: el pizarrón de la semana y el coach de cada día (docs/PANTALLA_GYM.md).
--
-- Joseph, 4 dic 2026: que cualquiera de los admins —David, Arturo o él— arme el pizarrón de la
-- semana: qué rutina sale en la tele cada día y el nombre del coach que está ese día.
--
-- · gym_screen_week: una fila por pantalla y día de la semana (dow 0 = lunes, como
--   coaching_week_templates). Se repite cada semana hasta que alguien la cambie. Sin rutina ese
--   día, la tele sigue con la rotación de las básicas; sin coach, no enseña ninguno.
-- · gym_screens.daily_board_on: el «fijar» de antes (daily_board_id) pasa a ser **solo hoy**.
--   Gana al pizarrón ese día y al siguiente deja de contar solo; antes se quedaba para siempre
--   y tapaba cualquier rotación. El fijo que había (PULL 1, puesto «para hoy» el 3 dic) queda
--   para hoy.
-- · La tele recibe el coach dentro de gym_screen_daily (misma llave, sin datos de nadie: es el
--   nombre que escribió un admin para enseñarlo).
-- · Todo se edita con RPCs de admin (is_habit_admin): la tabla no tiene políticas.

begin;

alter table public.gym_screens add column if not exists daily_board_on date;
update public.gym_screens
set daily_board_on = (now() at time zone 'America/Mazatlan')::date
where daily_board_id is not null and daily_board_on is null;

create table if not exists public.gym_screen_week (
  screen_id  text not null references public.gym_screens(id) on delete cascade,
  dow        smallint not null check (dow between 0 and 6),
  board_id   uuid references public.boards(id) on delete set null,
  coach_name text check (coach_name is null or char_length(coach_name) between 1 and 40),
  updated_by uuid references public.profiles(id) on delete set null,
  updated_at timestamptz not null default now(),
  primary key (screen_id, dow)
);
alter table public.gym_screen_week enable row level security;
revoke all on public.gym_screen_week from public, anon, authenticated;

-- Hoy en Mazatlán, como día de la semana con lunes = 0.
create or replace function public.gym_screen_today_dow()
returns integer
language sql
stable
set search_path = public
as $$
  select extract(isodow from (now() at time zone 'America/Mazatlan')::date)::integer - 1;
$$;

-- Una rutina del gym que la tele puede enseñar.
create or replace function public.gym_screen_board_ok(p_board uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.boards b
    where b.id = p_board and b.owner_id is null and b.archived_at is null
      and jsonb_typeof(b.exercises) = 'array' and jsonb_array_length(b.exercises) > 0);
$$;

-- La rutina que toca hoy: la fijada solo para hoy → la del pizarrón → la rotación de las básicas.
create or replace function public.gym_screen_daily_board(p_screen text)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  with fixed as (
    select s.daily_board_id as id
    from public.gym_screens s
    where s.id = p_screen and s.daily_board_on = (now() at time zone 'America/Mazatlan')::date
      and public.gym_screen_board_ok(s.daily_board_id)
  ), week as (
    select w.board_id as id
    from public.gym_screen_week w
    where w.screen_id = p_screen and w.dow = public.gym_screen_today_dow()
      and public.gym_screen_board_ok(w.board_id)
  ), starters as (
    select b.id, row_number() over (order by b.name, b.id) - 1 as n, count(*) over () as total
    from public.boards b
    where b.is_starter and b.owner_id is null and b.archived_at is null
      and jsonb_typeof(b.exercises) = 'array' and jsonb_array_length(b.exercises) > 0
  )
  select coalesce(
    (select id from fixed),
    (select id from week),
    (select id from starters
     where n = (((now() at time zone 'America/Mazatlan')::date - date '2026-01-05') % greatest(total, 1)))
  );
$$;

-- El coach de hoy según el pizarrón (null si nadie lo escribió).
create or replace function public.gym_screen_coach_today(p_screen text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select w.coach_name from public.gym_screen_week w
  where w.screen_id = p_screen and w.dow = public.gym_screen_today_dow();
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
  v_coach  text;
begin
  select * into v_screen from public.gym_screens where id = p_screen;
  if not found or p_key is null or v_screen.access_key <> p_key then
    return jsonb_build_object('ok', false, 'error', 'KEY');
  end if;
  v_coach := case when v_screen.mode = 'off' then null else public.gym_screen_coach_today(p_screen) end;
  v_id := public.gym_screen_daily_board(p_screen);
  if v_id is null then return jsonb_build_object('ok', true, 'board', null, 'coach', v_coach); end if;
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

  return jsonb_build_object('ok', true,
    'fixed', coalesce(v_screen.daily_board_on = (now() at time zone 'America/Mazatlan')::date, false),
    'coach', v_coach,
    'board', jsonb_build_object('id', v_board.id, 'title', v_board.name, 'color', v_board.color,
      'exercises', v_ex));
end;
$$;

-- Lo que el control necesita para el pizarrón y para «solo hoy», en una sola respuesta.
create or replace function public.gym_screen_daily_options(p_screen text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'America/Mazatlan')::date;
  v_dow   integer := public.gym_screen_today_dow();
  v_fixed uuid;
  v_week  uuid;
  v_id    uuid;
begin
  if auth.uid() is null or not public.is_habit_admin() then
    raise exception 'NOT_ADMIN';
  end if;
  select case when s.daily_board_on = v_today then s.daily_board_id end into v_fixed
  from public.gym_screens s where s.id = p_screen;
  select w.board_id into v_week from public.gym_screen_week w
  where w.screen_id = p_screen and w.dow = v_dow and public.gym_screen_board_ok(w.board_id);
  v_id := public.gym_screen_daily_board(p_screen);
  return jsonb_build_object(
    'fixed', v_fixed,
    'today', v_id,
    'today_dow', v_dow,
    'source', case when v_fixed is not null and v_fixed = v_id then 'today'
                   when v_week is not null and v_week = v_id then 'week'
                   else 'auto' end,
    'coach', public.gym_screen_coach_today(p_screen),
    'week', (select coalesce(jsonb_agg(jsonb_build_object('dow', d, 'board_id', w.board_id,
               'coach_name', w.coach_name) order by d), '[]'::jsonb)
             from generate_series(0, 6) d
             left join public.gym_screen_week w on w.screen_id = p_screen and w.dow = d),
    -- Las básicas primero (las que rotan solas), luego las demás rutinas del gym.
    'boards', (select coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'name', b.name,
        'n', jsonb_array_length(b.exercises), 'starter', b.is_starter)
        order by b.is_starter desc, b.name, b.id), '[]'::jsonb)
      from public.boards b
      where b.owner_id is null and b.archived_at is null
        and jsonb_typeof(b.exercises) = 'array' and jsonb_array_length(b.exercises) > 0),
    'starters', (select coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'name', b.name,
        'n', jsonb_array_length(b.exercises)) order by b.name, b.id), '[]'::jsonb)
      from public.boards b
      where b.is_starter and b.owner_id is null and b.archived_at is null
        and jsonb_typeof(b.exercises) = 'array' and jsonb_array_length(b.exercises) > 0));
end;
$$;

-- «Solo hoy»: fijar una rutina para hoy (o null para volver al pizarrón).
create or replace function public.gym_screen_set_daily(p_screen text, p_board uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.is_habit_admin() then
    raise exception 'NOT_ADMIN';
  end if;
  if p_board is not null and not public.gym_screen_board_ok(p_board) then
    raise exception 'NO_BOARD';
  end if;
  update public.gym_screens
  set daily_board_id = p_board,
      daily_board_on = case when p_board is null then null else (now() at time zone 'America/Mazatlan')::date end,
      updated_at = now()
  where id = p_screen;
  if not found then raise exception 'NO_SCREEN'; end if;
  update public.gym_screen_pings set reload_nonce = reload_nonce + 1, bumped_at = now()
  where screen_id = p_screen;
  return public.gym_screen_daily_options(p_screen);
end;
$$;

-- Un día del pizarrón: su rutina y su coach. Los dos vacíos borran el día.
create or replace function public.gym_screen_week_set(p_screen text, p_dow integer, p_board uuid, p_coach text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_coach text := nullif(btrim(regexp_replace(coalesce(p_coach, ''), '\s+', ' ', 'g')), '');
begin
  if auth.uid() is null or not public.is_habit_admin() then
    raise exception 'NOT_ADMIN';
  end if;
  if p_dow is null or p_dow < 0 or p_dow > 6 then raise exception 'WEEK_DOW'; end if;
  if p_board is not null and not public.gym_screen_board_ok(p_board) then raise exception 'NO_BOARD'; end if;
  if char_length(coalesce(v_coach, '')) > 40 then raise exception 'COACH_NAME'; end if;
  if not exists (select 1 from public.gym_screens where id = p_screen) then raise exception 'NO_SCREEN'; end if;

  if p_board is null and v_coach is null then
    delete from public.gym_screen_week where screen_id = p_screen and dow = p_dow;
  else
    insert into public.gym_screen_week (screen_id, dow, board_id, coach_name, updated_by, updated_at)
    values (p_screen, p_dow, p_board, v_coach, auth.uid(), now())
    on conflict (screen_id, dow) do update set
      board_id = excluded.board_id, coach_name = excluded.coach_name,
      updated_by = excluded.updated_by, updated_at = excluded.updated_at;
  end if;

  -- Si es el día de hoy, la tele lo cambia al momento.
  if p_dow = public.gym_screen_today_dow() then
    update public.gym_screen_pings set reload_nonce = reload_nonce + 1, bumped_at = now()
    where screen_id = p_screen;
  end if;
  return public.gym_screen_daily_options(p_screen);
end;
$$;

revoke all on function public.gym_screen_today_dow() from public, anon, authenticated;
revoke all on function public.gym_screen_board_ok(uuid) from public, anon, authenticated;
revoke all on function public.gym_screen_daily_board(text) from public, anon, authenticated;
revoke all on function public.gym_screen_coach_today(text) from public, anon, authenticated;
revoke all on function public.gym_screen_daily(text, text) from public, anon, authenticated;
revoke all on function public.gym_screen_daily_options(text) from public, anon, authenticated;
revoke all on function public.gym_screen_set_daily(text, uuid) from public, anon, authenticated;
revoke all on function public.gym_screen_week_set(text, integer, uuid, text) from public, anon, authenticated;

grant execute on function public.gym_screen_daily(text, text) to anon, authenticated;
grant execute on function public.gym_screen_daily_options(text) to authenticated;
grant execute on function public.gym_screen_set_daily(text, uuid) to authenticated;
grant execute on function public.gym_screen_week_set(text, integer, uuid, text) to authenticated;

commit;
