-- 163 — La pantalla del gym: avisos del gym escritos desde el control (docs/PANTALLA_GYM.md).
--
-- Joseph, 2 dic 2026: «Cerrado el 25 de diciembre», «Nueva clase de David el sábado». Un admin
-- escribe un aviso corto en /pantalla?control con una fecha hasta la que se ve, y entra a la
-- rotación de la esquina de la tele junto a «Sal en la pantalla», los lugares libres y David.
-- Se quita solo al pasar su fecha, o antes desde el control.
--
-- Nadie lee la tabla directo (RLS sin políticas): el admin la escribe y lee por RPC, y la tele
-- recibe los vigentes dentro de gym_screen_promo, con su llave, como el resto de la esquina.
-- Publicar o quitar un aviso sube reload_nonce para que la tele lo enseñe al momento (sin eso
-- tardaría hasta 2 min, lo que tarda en volver a pedir la esquina).

begin;

create table if not exists public.gym_screen_notices (
  id         uuid primary key default gen_random_uuid(),
  screen_id  text not null references public.gym_screens(id) on delete cascade,
  title      text not null check (char_length(btrim(title)) between 1 and 60),
  body       text check (body is null or char_length(body) <= 140),
  starts_on  date not null default ((now() at time zone 'America/Mazatlan')::date),
  ends_on    date not null,
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  check (ends_on >= starts_on and ends_on <= starts_on + 90)
);
create index if not exists gym_screen_notices_screen on public.gym_screen_notices (screen_id, ends_on);
alter table public.gym_screen_notices enable row level security;
revoke all on public.gym_screen_notices from public, anon, authenticated;

-- Los avisos que todavía no vencen (el control los lista para quitarlos).
create or replace function public.gym_screen_notice_list(p_screen text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.is_habit_admin() then raise exception 'NOT_ADMIN'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'title', n.title, 'body', n.body,
            'starts_on', n.starts_on, 'ends_on', n.ends_on) order by n.created_at desc), '[]'::jsonb)
          from public.gym_screen_notices n
          where n.screen_id = p_screen and n.ends_on >= (now() at time zone 'America/Mazatlan')::date);
end;
$$;

-- Publicar: título obligatorio (60), detalle opcional (140), hasta qué día se ve (de hoy a 90 días).
create or replace function public.gym_screen_notice_add(p_screen text, p_title text, p_body text, p_until date)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'America/Mazatlan')::date;
begin
  if auth.uid() is null or not public.is_habit_admin() then raise exception 'NOT_ADMIN'; end if;
  if coalesce(btrim(p_title), '') = '' or char_length(btrim(p_title)) > 60 then raise exception 'NOTICE_TITLE'; end if;
  if char_length(coalesce(btrim(p_body), '')) > 140 then raise exception 'NOTICE_BODY'; end if;
  if p_until is null or p_until < v_today or p_until > v_today + 90 then raise exception 'NOTICE_DATE'; end if;
  insert into public.gym_screen_notices (screen_id, title, body, starts_on, ends_on, created_by)
  values (p_screen, btrim(p_title), nullif(btrim(coalesce(p_body, '')), ''), v_today, p_until, auth.uid());
  update public.gym_screen_pings set reload_nonce = reload_nonce + 1, bumped_at = now() where screen_id = p_screen;
  return public.gym_screen_notice_list(p_screen);
end;
$$;

create or replace function public.gym_screen_notice_delete(p_screen text, p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.is_habit_admin() then raise exception 'NOT_ADMIN'; end if;
  delete from public.gym_screen_notices where id = p_id and screen_id = p_screen;
  update public.gym_screen_pings set reload_nonce = reload_nonce + 1, bumped_at = now() where screen_id = p_screen;
  return public.gym_screen_notice_list(p_screen);
end;
$$;

create or replace function public.gym_screen_promo(p_screen text, p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_screen public.gym_screens%rowtype;
  v_today  date := (now() at time zone 'America/Mazatlan')::date;
  v_next   integer;
  v_spots  jsonb;
  v_david  jsonb;
  v_notes  jsonb;
begin
  select * into v_screen from public.gym_screens where id = p_screen;
  if not found or p_key is null or v_screen.access_key <> p_key then
    return jsonb_build_object('ok', false, 'error', 'KEY');
  end if;
  if v_screen.mode = 'off' then
    return jsonb_build_object('ok', true, 'spots', '[]'::jsonb, 'david', '[]'::jsonb, 'notices', '[]'::jsonb);
  end if;

  -- La siguiente media hora que todavía no empieza.
  v_next := floor(extract(epoch from now() - public.habit_slot_start(v_today, 0)) / 1800)::integer + 1;

  select coalesce(jsonb_agg(jsonb_build_object('idx', s.idx, 'time', public.habit_fmt_slot(s.idx), 'free', s.free)
                            order by s.idx), '[]'::jsonb)
  into v_spots
  from (
    select h.idx, (
      select case when bool_or(st.closed) then 0 else min(4 - st.taken) end
      from generate_series(0, 2) k
      cross join lateral public.habit_slot_state(v_today + ((h.idx + k) / 48), (h.idx + k) % 48, null) st
    ) as free
    -- Las próximas seis horas de hoy: más adelante no le sirve a quien está viendo la tele.
    from generate_series(v_next, least(47, v_next + 11)) h(idx)
  ) s
  where s.free > 0;

  select coalesce(jsonb_agg(jsonb_build_object('ds', d.ds, 'idx', d.start_idx, 'time', public.habit_fmt_slot(d.start_idx),
                                               'starts_at', d.starts_at, 'remaining', d.remaining)
                            order by d.starts_at), '[]'::jsonb)
  into v_david
  from (
    select c.ds, c.start_idx, t.starts_at, public.david_pilot_remaining(c.ds, c.start_idx) as remaining
    from public.david_classes c
    cross join lateral (select public.habit_slot_start(c.ds, c.start_idx) as starts_at) t
    where c.is_open and c.ds between v_today and v_today + 7
      and t.starts_at > now() + interval '32 minutes'
    order by t.starts_at
    limit 3
  ) d;

  -- Los avisos del gym vigentes hoy (163), los más nuevos primero.
  select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'title', n.title, 'body', n.body) order by n.created_at desc), '[]'::jsonb)
  into v_notes
  from (select * from public.gym_screen_notices n
        where n.screen_id = p_screen and v_today between n.starts_on and n.ends_on
        order by n.created_at desc limit 5) n;

  return jsonb_build_object('ok', true, 'spots', v_spots, 'david', v_david, 'notices', v_notes);
end;
$$;

revoke all on function public.gym_screen_notice_list(text) from public, anon, authenticated;
revoke all on function public.gym_screen_notice_add(text, text, text, date) from public, anon, authenticated;
revoke all on function public.gym_screen_notice_delete(text, uuid) from public, anon, authenticated;
revoke all on function public.gym_screen_promo(text, text) from public, anon, authenticated;
grant execute on function public.gym_screen_notice_list(text) to authenticated;
grant execute on function public.gym_screen_notice_add(text, text, text, date) to authenticated;
grant execute on function public.gym_screen_notice_delete(text, uuid) to authenticated;
grant execute on function public.gym_screen_promo(text, text) to anon, authenticated;

commit;
