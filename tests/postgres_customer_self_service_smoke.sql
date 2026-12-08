-- Smoke tests for public booking idempotency and customer self-service.
begin;
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',true);

do $$
declare
  v_owner uuid := '10000000-0000-4000-8000-000000000001';
  v_service bigint;
  v_public_token uuid;
  v_start timestamptz := now() + interval '3 days';
  v_first jsonb;
  v_replay jsonb;
  v_details jsonb;
  v_cancel jsonb;
  v_second jsonb;
  v_third jsonb;
  v_rescheduled jsonb;
  v_booking_id bigint;
  v_count integer;
  v_hash text;
begin
  insert into public.ep_services(
    user_id,name,booking_type,duration_minutes,price,currency,capacity,
    public_booking_enabled,cancellation_cutoff_minutes,reschedule_cutoff_minutes
  ) values (
    v_owner,'Self Service Consultation','consultation',30,0,'INR',1,
    true,0,0
  ) returning id,public_token into v_service,v_public_token;

  v_first:=public.ep_create_public_booking(
    v_public_token,'Demo Customer','demo@example.com',null,
    v_start,v_start+interval '30 minutes',1,'First request',
    'v1',true,repeat('1',64),repeat('2',64),repeat('c',64)
  );
  if coalesce((v_first->>'id')::bigint,0)<=0 then
    raise exception 'First public booking request did not create a booking.';
  end if;
  v_booking_id:=(v_first->>'id')::bigint;

  v_replay:=public.ep_create_public_booking(
    v_public_token,'Demo Customer','demo@example.com',null,
    v_start,v_start+interval '30 minutes',1,'First request',
    'v1',true,repeat('1',64),repeat('2',64),repeat('d',64)
  );
  if (v_replay->>'id')::bigint<>v_booking_id or (v_replay->>'idempotent_replay')::boolean is distinct from true then
    raise exception 'Duplicate request was not idempotent.';
  end if;
  select count(*) into v_count from public.ep_bookings
  where service_id=v_service and idempotency_key_hash=repeat('1',64);
  if v_count<>1 then raise exception 'Duplicate request created % booking rows.',v_count; end if;
  select customer_management_token_hash into v_hash from public.ep_bookings where id=v_booking_id;
  if v_hash<>repeat('d',64) then raise exception 'Idempotent replay did not rotate the management link hash.'; end if;
  if public.ep_get_customer_booking(repeat('c',64)) is not null then
    raise exception 'Previous management token remained active after a retry.';
  end if;
  v_details:=public.ep_get_customer_booking(repeat('d',64));
  if (v_details->>'booking_reference')::bigint<>v_booking_id then
    raise exception 'Customer could not view the booking with the current private token.';
  end if;

  -- Reusing a key with different booking details must fail instead of creating
  -- a second booking or silently changing the customer's original request.
  begin
    perform public.ep_create_public_booking(
      v_public_token,'Different Customer','different@example.com',null,
      v_start,v_start+interval '30 minutes',1,'Different request',
      'v1',true,repeat('1',64),repeat('e',64),repeat('f',64)
    );
    raise exception 'Mismatched idempotency key unexpectedly succeeded.';
  exception when others then
    if position('already used with different booking details' in lower(sqlerrm))=0 then
      raise;
    end if;
  end;

  -- A paid booking cancellation changes booking status, but does not falsify
  -- payment status; it marks the payment for manual reconciliation/refund review.
  update public.ep_bookings set payment_status='paid' where id=v_booking_id;
  v_cancel:=public.ep_manage_customer_booking(
    repeat('d',64),'cancel',null,null,repeat('f',64)
  );
  if v_cancel->>'status'<>'cancelled'
     or v_cancel->>'payment_status'<>'paid'
     or (v_cancel->>'payment_review_required')::boolean is distinct from true then
    raise exception 'Paid cancellation did not preserve payment state and request review.';
  end if;
  if public.ep_get_customer_booking(repeat('d',64)) is not null then
    raise exception 'Previous management token remained active after cancellation.';
  end if;
  if public.ep_get_customer_booking(repeat('f',64)) is null then
    raise exception 'Rotated management token cannot view the updated booking.';
  end if;

  -- Cancellation releases capacity for the same time range.
  v_second:=public.ep_create_public_booking(
    v_public_token,'Second Customer','second@example.com',null,
    v_start,v_start+interval '30 minutes',1,'Replacement request',
    'v1',true,repeat('3',64),repeat('4',64),repeat('e',64)
  );
  if coalesce((v_second->>'id')::bigint,0)<=0 then
    raise exception 'Capacity was not released after cancellation.';
  end if;

  -- Occupy a later slot, then ensure a reschedule into that slot is rejected.
  v_third:=public.ep_create_public_booking(
    v_public_token,'Third Customer','third@example.com',null,
    v_start+interval '60 minutes',v_start+interval '90 minutes',1,'Occupied slot',
    'v1',true,repeat('5',64),repeat('6',64),repeat('a',64)
  );
  begin
    perform public.ep_manage_customer_booking(
      repeat('e',64),'reschedule',
      v_start+interval '60 minutes',v_start+interval '90 minutes',repeat('b',64)
    );
    raise exception 'Reschedule into a full slot unexpectedly succeeded.';
  exception when others then
    if position('no longer available' in lower(sqlerrm))=0 then raise; end if;
  end;

  v_rescheduled:=public.ep_manage_customer_booking(
    repeat('e',64),'reschedule',
    v_start+interval '120 minutes',v_start+interval '150 minutes',repeat('b',64)
  );
  if v_rescheduled->>'status'<>'pending'
     or v_rescheduled->>'starts_at' is null
     or public.ep_get_customer_booking(repeat('e',64)) is not null
     or public.ep_get_customer_booking(repeat('b',64)) is null then
    raise exception 'Successful reschedule did not update the slot and rotate the token.';
  end if;

  -- Management RPCs and booking details are server-only.
  if has_function_privilege('anon','public.ep_get_customer_booking(text)','EXECUTE')
     or has_function_privilege('authenticated','public.ep_get_customer_booking(text)','EXECUTE')
     or has_function_privilege('anon','public.ep_manage_customer_booking(text,text,timestamp with time zone,timestamp with time zone,text)','EXECUTE')
     or has_function_privilege('authenticated','public.ep_manage_customer_booking(text,text,timestamp with time zone,timestamp with time zone,text)','EXECUTE')
     or has_function_privilege('anon','public.ep_create_public_booking(uuid,text,text,text,timestamp with time zone,timestamp with time zone,integer,text,text,boolean,text,text,text)','EXECUTE')
     or has_function_privilege('authenticated','public.ep_create_public_booking(uuid,text,text,text,timestamp with time zone,timestamp with time zone,integer,text,text,boolean,text,text,text)','EXECUTE')
     or not has_function_privilege('service_role','public.ep_get_customer_booking(text)','EXECUTE')
     or not has_function_privilege('service_role','public.ep_manage_customer_booking(text,text,timestamp with time zone,timestamp with time zone,text)','EXECUTE')
     or not has_function_privilege('service_role','public.ep_create_public_booking(uuid,text,text,text,timestamp with time zone,timestamp with time zone,integer,text,text,boolean,text,text,text)','EXECUTE')
     or not has_function_privilege('anon','public.ep_get_public_service(uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.ep_get_public_service(uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.ep_get_public_service(uuid)','EXECUTE')
     or has_function_privilege('anon','public.ep_attach_checkout_session(uuid,text)','EXECUTE')
     or has_function_privilege('authenticated','public.ep_attach_checkout_session(uuid,text)','EXECUTE')
     or not has_function_privilege('service_role','public.ep_attach_checkout_session(uuid,text)','EXECUTE')
     or has_function_privilege('anon','public.ep_cancel_public_booking(uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.ep_cancel_public_booking(uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.ep_cancel_public_booking(uuid)','EXECUTE') then
    raise exception 'Customer booking RPC permissions are too broad or too narrow.';
  end if;
end
$$;

rollback;
