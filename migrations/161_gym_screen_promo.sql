-- 161 — La pantalla del gym: lugares libres de hoy y clases de David (docs/PANTALLA_GYM.md).
--
-- Joseph, 1 dic 2026: que la tele trabaje para el gym. En la esquina del QR, por turnos con
-- «Sal en la pantalla», la tele anuncia a qué horas de hoy todavía hay lugar (con un QR que
-- lleva a Reservar) y las próximas clases de Entrena con David con los lugares que quedan
-- (con un QR que lleva a Inicio, donde se reservan).
--
-- Solo cuentas, nunca quién: la tele es anónima y esto se ve desde cualquier lado del gym.
-- Las reglas son las de siempre y viven en un solo lugar:
--   · el cupo de cada media hora es habit_slot_state (120): 4 lugares, bloqueos del admin y
--     reservas grupales incluidos. Una reserva normal ocupa 3 medias horas (90 min), así que
--     los lugares de una hora son el mínimo de sus tres medias horas; una clase de David
--     bloquea su hora en slot_blocks y por eso no sale como libre;
--   · los lugares de una clase de David son david_pilot_remaining (157), y solo salen las
--     abiertas que todavía se pueden pagar (más de 32 min antes, como david_pilot_slots).
-- Misma llave que gym_screen_state.

begin;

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
begin
  select * into v_screen from public.gym_screens where id = p_screen;
  if not found or p_key is null or v_screen.access_key <> p_key then
    return jsonb_build_object('ok', false, 'error', 'KEY');
  end if;
  if v_screen.mode = 'off' then
    return jsonb_build_object('ok', true, 'spots', '[]'::jsonb, 'david', '[]'::jsonb);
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

  return jsonb_build_object('ok', true, 'spots', v_spots, 'david', v_david);
end;
$$;

revoke all on function public.gym_screen_promo(text, text) from public, anon, authenticated;
grant execute on function public.gym_screen_promo(text, text) to anon, authenticated;

commit;
