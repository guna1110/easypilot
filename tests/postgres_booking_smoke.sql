-- Smoke-test booking, overlap protection, public requests and cancellation.
begin;

do $$
declare
  v_user uuid := '11111111-1111-4111-8111-111111111111';
  v_service_id bigint;
  v_public_service_id bigint;
  v_public_token uuid;
  v_start timestamptz := now() + interval '2 days';
  v_result jsonb;
  v_cancelled_id bigint;
  v_analytics jsonb;
begin
  perform set_config('request.jwt.claim.sub', v_user::text, true);

  insert into public.ep_services
    (name, booking_type, duration_minutes, price, currency, capacity)
  values ('Smoke Test Staff Service', 'appointment', 30, 10, 'USD', 1)
  returning id into v_service_id;

  perform public.ep_create_booking(
    v_service_id, 'Staff Customer', 'staff@example.com', null,
    v_start, v_start + interval '30 minutes', 1, null
  );

  begin
    perform public.ep_create_booking(
      v_service_id, 'Overbooked Customer', 'overbooked@example.com', null,
      v_start, v_start + interval '30 minutes', 1, null
    );
    raise exception 'Capacity smoke test failed: a duplicate booking was accepted.';
  exception when others then
    if position('not have enough remaining capacity' in lower(sqlerrm)) = 0 then
      raise;
    end if;
  end;

  insert into public.ep_services
    (name, booking_type, duration_minutes, price, currency, capacity, public_booking_enabled)
  values ('Smoke Test Public Service', 'consultation', 30, 0, 'INR', 1, true)
  returning id, public_token into v_public_service_id, v_public_token;

  v_result := public.ep_create_public_booking(
    v_public_token, 'Public Customer', 'public@example.com', null,
    v_start, v_start + interval '30 minutes', 1, null
  );

  if v_result->>'status' <> 'pending' then
    raise exception 'Public booking was not created as pending.';
  end if;
  if v_result ? 'public_confirmation_token' then
    raise exception 'Private booking confirmation token leaked from public RPC.';
  end if;
  v_cancelled_id := (v_result->>'id')::bigint;

  begin
    perform public.ep_create_public_booking(
      v_public_token, 'Second Public Customer', 'second@example.com', null,
      v_start, v_start + interval '30 minutes', 1, null
    );
    raise exception 'Public capacity smoke test failed: an overbooking was accepted.';
  exception when others then
    if position('no longer available' in lower(sqlerrm)) = 0 then
      raise;
    end if;
  end;

  perform public.ep_update_booking_status(v_cancelled_id, 'cancelled');

  v_result := public.ep_create_public_booking(
    v_public_token, 'Replacement Customer', 'replacement@example.com', null,
    v_start, v_start + interval '30 minutes', 1, null
  );
  if v_result->>'status' <> 'pending' then
    raise exception 'Capacity was not released after cancellation.';
  end if;

  v_analytics := public.ep_booking_analytics();
  if (v_analytics->>'total')::integer <> 3 then
    raise exception 'Analytics count mismatch. Expected 3 records, received %.', v_analytics->>'total';
  end if;
  if (v_analytics->>'cancelled')::integer <> 1 then
    raise exception 'Analytics cancellation count mismatch.';
  end if;
end
$$;

rollback;
