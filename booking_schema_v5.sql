-- EasyPilot customer booking self-service and idempotency V5
-- Apply after workspace_security_v1.sql. Safe to re-run.

alter table public.ep_services
  add column if not exists cancellation_cutoff_minutes integer not null default 1440
    check (cancellation_cutoff_minutes between 0 and 43200),
  add column if not exists reschedule_cutoff_minutes integer not null default 1440
    check (reschedule_cutoff_minutes between 0 and 43200);

alter table public.ep_bookings
  add column if not exists idempotency_key_hash text,
  add column if not exists request_fingerprint text,
  add column if not exists customer_management_token_hash text,
  add column if not exists customer_management_token_expires_at timestamptz;

create unique index if not exists ep_bookings_service_idempotency_idx
  on public.ep_bookings(service_id,idempotency_key_hash)
  where idempotency_key_hash is not null;
create unique index if not exists ep_bookings_management_token_idx
  on public.ep_bookings(customer_management_token_hash)
  where customer_management_token_hash is not null;

-- Extend the intentionally public catalogue with policy windows, while still
-- exposing no customer or internal booking data.
create or replace function public.ep_get_public_service(p_public_token uuid)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'id',s.id,'name',s.name,'booking_type',s.booking_type,
    'description',coalesce(s.description,''),'duration_minutes',s.duration_minutes,
    'price',s.price,'currency',s.currency,'capacity',s.capacity,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'support_email',coalesce(bp.support_email,''),'support_phone',coalesce(bp.support_phone,''),
    'website_url',coalesce(bp.website_url,''),'privacy_policy_url',coalesce(bp.privacy_policy_url,''),
    'terms_url',coalesce(bp.terms_url,''),'privacy_notice_version',coalesce(bp.privacy_notice_version,'v1'),
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes
  )
  from public.ep_services s
  left join public.ep_business_profiles bp on bp.user_id=s.user_id
  where s.public_token=p_public_token and s.public_booking_enabled=true and s.is_active=true
  limit 1;
$$;

-- Remove the prior public overload so callers cannot bypass idempotency/token setup.
drop function if exists public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean
);

create or replace function public.ep_create_public_booking(
  p_public_token uuid,
  p_customer_name text,
  p_customer_email text,
  p_customer_phone text,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_quantity integer,
  p_notes text,
  p_privacy_notice_version text,
  p_privacy_acknowledged boolean,
  p_idempotency_key_hash text,
  p_request_fingerprint text,
  p_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_service public.ep_services;
  v_booking public.ep_bookings;
  v_used integer;
  v_total numeric(12,2);
  v_replay boolean := false;
begin
  if p_customer_name is null or char_length(trim(p_customer_name)) not between 1 and 160 then
    raise exception 'Enter a valid customer name.';
  end if;
  if p_customer_email is null or char_length(p_customer_email)>254
     or p_customer_email !~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'Enter a valid email address.';
  end if;
  if p_privacy_acknowledged is distinct from true
     or p_privacy_notice_version is null
     or char_length(trim(p_privacy_notice_version)) not between 1 and 32 then
    raise exception 'Privacy notice acknowledgement is required.';
  end if;
  if p_starts_at is null or p_ends_at is null or p_starts_at<=now() or p_ends_at<=p_starts_at then
    raise exception 'Choose a future time range with an end after the start.';
  end if;
  if p_quantity is null or p_quantity<1 or p_quantity>100000 then
    raise exception 'Quantity must be between 1 and 100,000.';
  end if;
  if char_length(coalesce(p_customer_phone,''))>40 or char_length(coalesce(p_notes,''))>2000 then
    raise exception 'Phone or notes field is too long.';
  end if;
  if p_idempotency_key_hash is null or p_request_fingerprint is null or p_management_token_hash is null
     or p_idempotency_key_hash !~ '^[0-9a-f]{64}
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash is null or p_new_management_token_hash is null
     or p_management_token_hash !~ '^[0-9a-f]{64}
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;

     or p_request_fingerprint !~ '^[0-9a-f]{64}
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;

     or p_management_token_hash !~ '^[0-9a-f]{64}
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;
 then
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;

     or p_new_management_token_hash !~ '^[0-9a-f]{64}
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;

     or p_request_fingerprint !~ '^[0-9a-f]{64}
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;

     or p_management_token_hash !~ '^[0-9a-f]{64}
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;
 then
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;
 then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;

     or p_request_fingerprint !~ '^[0-9a-f]{64}
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;

     or p_management_token_hash !~ '^[0-9a-f]{64}
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;
 then
    raise exception 'Invalid booking request security metadata.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then raise exception 'This booking page is unavailable or disabled.'; end if;

  -- The service lock serializes same-service retries, so the idempotency key
  -- is checked before capacity and payment provider work.
  select * into v_booking from public.ep_bookings
  where service_id=v_service.id and idempotency_key_hash=p_idempotency_key_hash
  for update;
  if found then
    if v_booking.request_fingerprint is distinct from p_request_fingerprint then
      raise exception 'This request key was already used with different booking details. Start a new booking request.';
    end if;
    update public.ep_bookings
    set customer_management_token_hash=p_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
    v_replay:=true;
    return jsonb_build_object(
      'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
      'quantity',v_booking.quantity,'price_total',v_booking.price_total,
      'status',v_booking.status,'payment_status',v_booking.payment_status,
      'idempotent_replay',true,'stripe_session_id',v_booking.stripe_session_id,
      'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
    );
  end if;

  if p_ends_at-p_starts_at <> make_interval(mins=>v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;
  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id=v_service.user_id and service_id=v_service.id
    and status in ('pending','confirmed')
    and starts_at<p_ends_at and ends_at>p_starts_at;
  if v_used+p_quantity>v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total:=v_service.price*p_quantity;
  insert into public.ep_bookings(
    user_id,service_id,customer_name,customer_email,customer_phone,
    starts_at,ends_at,quantity,price_total,status,payment_status,notes,
    privacy_notice_version,privacy_acknowledged_at,idempotency_key_hash,
    request_fingerprint,customer_management_token_hash,customer_management_token_expires_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now(),p_idempotency_key_hash,
    p_request_fingerprint,p_management_token_hash,now()+interval '7 days'
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status,
    'idempotent_replay',false,'stripe_session_id',v_booking.stripe_session_id,
    'razorpay_payment_link_id',v_booking.razorpay_payment_link_id
  );
end;
$$;

create or replace function public.ep_get_customer_booking(p_management_token_hash text)
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'booking_reference',b.id,
    'service_name',s.name,
    'business_name',coalesce(bp.business_name,'Service provider'),
    'business_support_email',coalesce(bp.support_email,''),
    'customer_name',b.customer_name,
    'status',b.status,
    'starts_at',b.starts_at,
    'ends_at',b.ends_at,
    'duration_minutes',s.duration_minutes,
    'quantity',b.quantity,
    'price_total',b.price_total,
    'currency',s.currency,
    'payment_status',b.payment_status,
    'payment_review_required',b.payment_review_required,
    'cancellation_cutoff_minutes',s.cancellation_cutoff_minutes,
    'reschedule_cutoff_minutes',s.reschedule_cutoff_minutes,
    'management_expires_at',b.customer_management_token_expires_at
  )
  from public.ep_bookings b
  join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
  left join public.ep_business_profiles bp on bp.user_id=b.user_id
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  limit 1;
$$;

create or replace function public.ep_manage_customer_booking(
  p_management_token_hash text,
  p_action text,
  p_new_starts_at timestamptz,
  p_new_ends_at timestamptz,
  p_new_management_token_hash text
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_booking public.ep_bookings;
  v_service public.ep_services;
  v_profile public.ep_business_profiles;
  v_used integer;
  v_cutoff integer;
begin
  if p_management_token_hash !~ '^[0-9a-f]{64}$'
     or p_new_management_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid or expired booking-management link.';
  end if;
  if p_action not in ('cancel','reschedule') then
    raise exception 'Choose cancel or reschedule.';
  end if;
  select b.* into v_booking
  from public.ep_bookings b
  where b.customer_management_token_hash=p_management_token_hash
    and b.customer_management_token_expires_at>now()
  for update;
  if not found then raise exception 'This booking-management link is invalid, expired or already used.'; end if;

  select * into v_service from public.ep_services
  where id=v_booking.service_id and user_id=v_booking.user_id
  for update;
  if not found then raise exception 'The related service is unavailable.'; end if;

  if v_booking.status not in ('pending','confirmed') then
    raise exception 'This booking can no longer be changed online.';
  end if;

  if p_action='cancel' then
    v_cutoff:=v_service.cancellation_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The cancellation window has closed. Contact the business for help.';
    end if;
    update public.ep_bookings
    set status='cancelled',
        payment_review_required=case when payment_status='paid' then true else payment_review_required end,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  else
    v_cutoff:=v_service.reschedule_cutoff_minutes;
    if v_booking.starts_at<=now()+make_interval(mins=>v_cutoff) then
      raise exception 'The rescheduling window has closed. Contact the business for help.';
    end if;
    if p_new_starts_at is null or p_new_ends_at is null
       or p_new_starts_at<=now() or p_new_ends_at<=p_new_starts_at
       or p_new_ends_at-p_new_starts_at<>make_interval(mins=>v_service.duration_minutes) then
      raise exception 'Choose a valid future time with the service duration.';
    end if;
    select coalesce(sum(quantity),0)::integer into v_used
    from public.ep_bookings
    where user_id=v_booking.user_id and service_id=v_booking.service_id
      and id<>v_booking.id and status in ('pending','confirmed')
      and starts_at<p_new_ends_at and ends_at>p_new_starts_at;
    if v_used+v_booking.quantity>v_service.capacity then
      raise exception 'That time is no longer available. Please choose another time.';
    end if;
    update public.ep_bookings
    set starts_at=p_new_starts_at,ends_at=p_new_ends_at,
        customer_management_token_hash=p_new_management_token_hash,
        customer_management_token_expires_at=now()+interval '7 days'
    where id=v_booking.id returning * into v_booking;
  end if;

  select * into v_profile from public.ep_business_profiles where user_id=v_booking.user_id;
  return jsonb_build_object(
    'booking_reference',v_booking.id,'service_name',v_service.name,
    'business_name',coalesce(v_profile.business_name,'Service provider'),
    'business_support_email',coalesce(v_profile.support_email,''),
    'customer_email',v_booking.customer_email,
    'customer_name',v_booking.customer_name,
    'status',v_booking.status,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'currency',v_service.currency,'payment_status',v_booking.payment_status,
    'payment_review_required',v_booking.payment_review_required
  );
end;
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;
grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to anon, authenticated;

revoke all on function public.ep_get_customer_booking(text) from public, anon, authenticated;
revoke all on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) from public, anon, authenticated;
grant execute on function public.ep_get_customer_booking(text) to service_role;
grant execute on function public.ep_manage_customer_booking(text,text,timestamptz,timestamptz,text) to service_role;
