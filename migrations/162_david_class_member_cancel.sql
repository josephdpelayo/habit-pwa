begin;

-- El socio cancela su clase con David desde la app (2 dic 2026).
--
-- Hasta hoy keep_david_pilot_time (147) rechazaba la cancelación de cualquiera que
-- no fuera admin o recepción ("Solicita la cancelación ... en recepción"), y la app
-- enseñaba «Cambios en recepción» en lugar del botón. Joseph: los clientes deben
-- poder cancelarla.
--
-- Reglas: las mismas de cualquier reserva (cancel_my_booking: 12 h antes, o dentro
-- de las 2 h siguientes a reservar; nunca una que ya empezó). Cambiar de horario
-- sigue siendo en recepción: una clase es una hora fija.
--
-- Lo que se devuelve:
--   · con boleto: el boleto (david_credits_used), como ya lo hacía el trigger;
--   · con mensualidad: nada, no costó;
--   · pagada en Stripe (110 MXN, sin boleto): una visita, para que no pierda lo
--     que pagó. Solo cuando cancela el socio; si cancela el admin, decide él.
-- cancel_my_booking ya no suma su +1 genérico a una clase con David: credit_charged
-- y david_credits_used dicen lo mismo, y con los dos se devolvía doble.

create or replace function public.keep_david_pilot_time()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if old.coach_david and (new.ds, new.start_idx, new.slots_used)
    is distinct from (old.ds, old.start_idx, old.slots_used) then
    raise exception 'Solicita el cambio de horario de tu sesión con David en recepción.';
  end if;
  if old.coach_david and old.status = 'active' and new.status = 'cancelled'
    and old.david_credits_used > 0 then
    update public.profiles set credits = credits + old.david_credits_used
    where id = old.user_id and credits < 999;
  end if;
  if old.coach_david and (new.coach_david, new.david_credits_used)
    is distinct from (old.coach_david, old.david_credits_used) then
    raise exception 'No se puede cambiar el cobro de esta reserva.';
  end if;
  return new;
end;
$$;

create or replace function public.cancel_my_booking(p_booking_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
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

  -- canCancelBk(): con 12 h o más de anticipación, o dentro de las 2 h
  -- siguientes a haber reservado. Nunca una que ya empezó.
  v_start := public.habit_slot_start(v_booking.ds, v_booking.start_idx);
  if v_start <= now() then raise exception 'BOOKING_STARTED'; end if;
  if v_start - now() < interval '12 hours'
     and now() - v_booking.created_at > interval '2 hours' then
    raise exception 'CANCEL_WINDOW_CLOSED';
  end if;

  select * into v_profile from public.profiles where id = v_uid for update;

  if coalesce(v_booking.coach_david, false) then
    -- El boleto lo devuelve el trigger keep_david_pilot_time; aquí solo la
    -- clase pagada en Stripe, que no usó boleto.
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

  -- Mismo coalesce que en book_my_slot: sin él, quien tiene visitas sueltas
  -- sin plan_id cancelaba y no recuperaba la visita (refunded = null).
  v_unlimited := coalesce(v_profile.credits, 0) >= 999
    or coalesce(v_profile.plan_id in ('im', 'gm'), false);
  -- Devuelve lo que cobró. Una reserva de antes de la 120 no lo sabe,
  -- y se decide como antes: si el plan de hoy no es ilimitado. Un plan
  -- ilimitado vigente no recibe visitas sueltas, que no significarían nada.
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
$$;

revoke all on function public.cancel_my_booking(uuid) from public, anon;
grant execute on function public.cancel_my_booking(uuid) to authenticated;

commit;
