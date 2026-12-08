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
  v_public_details jsonb;
  v_claim boolean;
  v_paid_service_id bigint;
  v_paid_token uuid;
  v_paid_booking_id bigint;
  v_paid_result jsonb;
  v_notification jsonb;
  v_notification_count integer;
begin
  perform set_config('request.jwt.claim.sub', v_user::text, true);

  insert into public.ep_business_profiles(
    user_id,business_name,support_email,privacy_policy_url,terms_url,privacy_notice_version
  ) values (
    v_user,'Smoke Test Clinic','support@example.com',
    'https://example.com/privacy','https://example.com/terms','v1'
  );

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

  v_public_details := public.ep_get_public_service(v_public_token);
  if v_public_details->>'business_name' <> 'Smoke Test Clinic' then
    raise exception 'Public service did not return the business profile.';
  end if;
  if v_public_details->>'privacy_policy_url' <> 'https://example.com/privacy' then
    raise exception 'Public service did not return the configured privacy notice URL.';
  end if;

  v_result := public.ep_create_public_booking(
    v_public_token, 'Public Customer', 'public@example.com', null,
    v_start, v_start + interval '30 minutes', 1, null, 'v1', true, repeat('3',64), repeat('e',64), repeat('f',64), repeat('2',64), repeat('c',64), repeat('d',64), repeat('1',64), repeat('a',64), repeat('b',64)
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
      v_start, v_start + interval '30 minutes', 1, null, 'v1', true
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
    v_start, v_start + interval '30 minutes', 1, null, 'v1', true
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

  -- V4: atomic payment state transition, duplicate suppression and email outbox.
  insert into public.ep_services
    (name, booking_type, duration_minutes, price, currency, capacity, public_booking_enabled)
  values ('Smoke Test Paid Service', 'appointment', 30, 500, 'INR', 1, true)
  returning id, public_token into v_paid_service_id, v_paid_token;

  v_result := public.ep_create_public_booking(
    v_paid_token, 'Paid Customer', 'paid@example.com', null,
    v_start + interval '1 hour', v_start + interval '1 hour 30 minutes', 1, null, 'v1', true, repeat('4',64), repeat('1',64), repeat('2',64)
  );
  v_paid_booking_id := (v_result->>'id')::bigint;
  update public.ep_bookings
  set payment_provider='razorpay', razorpay_payment_link_id='plink_smoke_paid'
  where id=v_paid_booking_id;

  begin
    perform public.ep_process_payment_webhook(
      'razorpay','evt_smoke_bad_amount','payment_link.paid','plink_smoke_paid',
      v_paid_booking_id,'paid',49999,'INR',null
    );
    raise exception 'Payment amount mismatch was incorrectly accepted.';
  exception when others then
    if position('payment amount does not match' in lower(sqlerrm))=0 then
      raise;
    end if;
  end;

  v_paid_result := public.ep_process_payment_webhook(
    'razorpay','evt_smoke_paid','payment_link.paid','plink_smoke_paid',
    v_paid_booking_id,'paid',50000,'INR',null
  );
  if v_paid_result->>'booking_status' <> 'confirmed'
     or v_paid_result->>'payment_status' <> 'paid'
     or v_paid_result->>'payment_review_required' <> 'false' then
    raise exception 'Verified payment did not confirm the pending booking: %',v_paid_result;
  end if;

  v_paid_result := public.ep_process_payment_webhook(
    'razorpay','evt_smoke_paid','payment_link.paid','plink_smoke_paid',
    v_paid_booking_id,'paid',50000,'INR',null
  );
  if v_paid_result->>'duplicate' <> 'true' then
    raise exception 'Duplicate payment event was not safely ignored.';
  end if;

  -- A second provider event ID for the same already-paid booking must not email twice.
  v_paid_result := public.ep_process_payment_webhook(
    'razorpay','evt_smoke_paid_async','payment_link.paid','plink_smoke_paid',
    v_paid_booking_id,'paid',50000,'INR',null
  );
  if v_paid_result->>'payment_status' <> 'paid' then
    raise exception 'Second success event for an already-paid booking was not acknowledged.';
  end if;

  select count(*) into v_notification_count
  from public.ep_payment_notifications
  where provider='razorpay' and event_id='evt_smoke_paid';
  if v_notification_count <> 1 then
    raise exception 'Expected exactly one queued email notification for a payment event.';
  end if;

  -- A payment arriving after cancellation must not restore the booking slot.
  v_result := public.ep_create_public_booking(
    v_paid_token, 'Cancelled Paid Customer', 'cancelled@example.com', null,
    v_start + interval '2 hours', v_start + interval '2 hours 30 minutes', 1, null, 'v1', true, repeat('5',64), repeat('3',64), repeat('4',64)
  );
  v_paid_booking_id := (v_result->>'id')::bigint;
  update public.ep_bookings
  set payment_provider='razorpay', razorpay_payment_link_id='plink_smoke_cancelled'
  where id=v_paid_booking_id;
  update public.ep_bookings set status='cancelled' where id=v_paid_booking_id;

  v_paid_result := public.ep_process_payment_webhook(
    'razorpay','evt_smoke_cancelled','payment_link.paid','plink_smoke_cancelled',
    v_paid_booking_id,'paid',50000,'INR',null
  );
  if v_paid_result->>'booking_status' <> 'cancelled'
     or v_paid_result->>'payment_status' <> 'paid'
     or v_paid_result->>'payment_review_required' <> 'true' then
    raise exception 'Late payment did not flag the cancelled booking for review: %',v_paid_result;
  end if;

  v_notification := public.ep_claim_payment_notification();
  if v_notification is null or v_notification->>'id' is null then
    raise exception 'The payment notification outbox did not yield a queued message.';
  end if;
  perform public.ep_finish_payment_notification((v_notification->>'id')::bigint,true,null);

  v_claim := public.ep_claim_webhook_event('razorpay','evt_smoke_test','payment_link.paid');
  if not v_claim then
    raise exception 'First webhook event claim was not accepted.';
  end if;
  v_claim := public.ep_claim_webhook_event('razorpay','evt_smoke_test','payment_link.paid');
  if v_claim then
    raise exception 'Duplicate webhook event claim was incorrectly accepted.';
  end if;
  perform public.ep_finish_webhook_event('razorpay','evt_smoke_test','failed','test retry');
  v_claim := public.ep_claim_webhook_event('razorpay','evt_smoke_test','payment_link.paid');
  if not v_claim then
    raise exception 'Failed webhook event could not be reclaimed for retry.';
  end if;
  perform public.ep_finish_webhook_event('razorpay','evt_smoke_test','processed',null);
  v_claim := public.ep_claim_webhook_event('razorpay','evt_smoke_test','payment_link.paid');
  if v_claim then
    raise exception 'Processed webhook event was incorrectly re-claimed.';
  end if;

end
$$;


-- Customer support V1: authenticated users can create and read only their own tickets.
set local role authenticated;
select set_config('request.jwt.claim.sub','11111111-1111-4111-8111-111111111111',true);
insert into public.ep_support_tickets(subject,category,priority,message)
values ('Support ownership test','general','normal','Test ticket belonging to user one.');
do $support_test$
begin
  if (select count(*) from public.ep_support_tickets where subject='Support ownership test') <> 1 then
    raise exception 'Support ticket owner could not read their own ticket.';
  end if;
end
$support_test$;
select set_config('request.jwt.claim.sub','22222222-2222-4222-8222-222222222222',true);
do $support_test$
begin
  if exists (select 1 from public.ep_support_tickets where subject='Support ownership test') then
    raise exception 'Support ticket leaked across user accounts.';
  end if;
end
$support_test$;
reset role;

rollback;
