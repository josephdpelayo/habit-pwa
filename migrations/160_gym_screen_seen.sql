-- 160 — La pantalla del gym: saber desde el control que la tele está viva (docs/PANTALLA_GYM.md).
--
-- Joseph, 1 dic 2026: la tele va a estar en el gym y él no. Si alguien la apaga, se queda sin
-- internet, se cierra el navegador o los videos no corren en ese aparato, no había forma de
-- saberlo sin ir. Ahora la tele avisa cada minuto (gym_screen_seen_ping) y el control enseña
-- «conectada hace 40 s», con qué versión, de qué tamaño y cuántos videos le corren.
--
-- Va en su propia tabla y no en gym_screens ni en gym_screen_pings a propósito: esas dos
-- despiertan a la tele por Realtime (triggers de la 152), y una tele que escribe cada minuto
-- se despertaría a sí misma cada minuto. Nadie la lee directo (RLS sin políticas, sin
-- permisos): la tele la escribe con su llave y el admin la lee con gym_screen_health.

begin;

create table if not exists public.gym_screen_seen (
  screen_id  text primary key references public.gym_screens(id) on delete cascade,
  seen_at    timestamptz not null default now(),
  version    text,
  -- Lo que la tele estaba enseñando: ok (en marcha), off (apagada, la hora).
  view       text,
  lite       boolean not null default false,
  fullscreen boolean not null default false,
  width      integer,
  height     integer,
  -- Videos de YouTube en pantalla y cuántos contestaron (corren en ese aparato).
  yt_total   integer,
  yt_ok      integer,
  user_agent text
);
alter table public.gym_screen_seen enable row level security;
revoke all on public.gym_screen_seen from public, anon, authenticated;

-- La tele avisa. Con la llave equivocada no escribe nada; como mucho una vez cada 20 s.
create or replace function public.gym_screen_seen_ping(p_screen text, p_key text, p_info jsonb)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_screen public.gym_screens%rowtype;
  v_info   jsonb := case when jsonb_typeof(p_info) = 'object' then p_info else '{}'::jsonb end;
  v_int    integer;
begin
  select * into v_screen from public.gym_screens where id = p_screen;
  if not found or p_key is null or v_screen.access_key <> p_key then return false; end if;

  insert into public.gym_screen_seen as s (screen_id, seen_at, version, view, lite, fullscreen, width, height, yt_total, yt_ok, user_agent)
  values (p_screen, now(),
    left(v_info->>'v', 32),
    case when v_info->>'view' in ('ok', 'off', 'loading') then v_info->>'view' end,
    coalesce(v_info->>'lite', '') = 'true',
    coalesce(v_info->>'fs', '') = 'true',
    case when (v_info->>'w') ~ '^\d{1,5}$' then (v_info->>'w')::integer end,
    case when (v_info->>'h') ~ '^\d{1,5}$' then (v_info->>'h')::integer end,
    case when (v_info->>'yt') ~ '^\d{1,3}$' then (v_info->>'yt')::integer end,
    case when (v_info->>'ytOk') ~ '^\d{1,3}$' then (v_info->>'ytOk')::integer end,
    left(v_info->>'ua', 200))
  on conflict (screen_id) do update set
    seen_at = excluded.seen_at, version = excluded.version, view = excluded.view, lite = excluded.lite,
    fullscreen = excluded.fullscreen, width = excluded.width, height = excluded.height,
    yt_total = excluded.yt_total, yt_ok = excluded.yt_ok, user_agent = excluded.user_agent
  where s.seen_at < now() - interval '20 seconds';
  get diagnostics v_int = row_count;
  return v_int > 0;
end;
$$;

-- El control: la última vez que se supo de la tele (null si nunca).
create or replace function public.gym_screen_health(p_screen text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.is_habit_admin() then
    raise exception 'NOT_ADMIN';
  end if;
  return (select jsonb_build_object('now', now(), 'seen_at', s.seen_at, 'version', s.version, 'view', s.view,
            'lite', s.lite, 'fullscreen', s.fullscreen, 'width', s.width, 'height', s.height,
            'yt_total', s.yt_total, 'yt_ok', s.yt_ok, 'user_agent', s.user_agent)
          from public.gym_screen_seen s where s.screen_id = p_screen);
end;
$$;

revoke all on function public.gym_screen_seen_ping(text, text, jsonb) from public, anon, authenticated;
revoke all on function public.gym_screen_health(text) from public, anon, authenticated;
grant execute on function public.gym_screen_seen_ping(text, text, jsonb) to anon, authenticated;
grant execute on function public.gym_screen_health(text) to authenticated;

commit;
