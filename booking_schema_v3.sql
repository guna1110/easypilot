-- EasyPilot Commercial Pilot Readiness V3
-- Run once after supabase_schema.sql, booking_schema.sql and booking_schema_v2.sql.

create table if not exists public.ep_business_profiles (
  user_id uuid primary key default auth.uid(),
  business_name text not null check (char_length(trim(business_name)) between 2 and 160),
  support_email text,
  support_phone text,
  website_url text,
  privacy_policy_url text,
  terms_url text,
  privacy_notice_version text not null default 'v1' check (char_length(privacy_notice_version) between 1 and 32),
  updated_at timestamptz not null default now()
);

alter table public.ep_business_profiles enable row level security;
drop policy if exists "users manage own business profile" on public.ep_business_profiles;
create policy "users manage own business profile" on public.ep_business_profiles
  for all to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);
grant select, insert, update, delete on public.ep_business_profiles to authenticated;

alter table public.ep_bookings
  add column if not exists privacy_notice_version text,
  add column if not exists privacy_acknowledged_at timestamptz,
  add column if not exists payment_provider text not null default 'manual',
  add column if not exists razorpay_payment_link_id text,
  add column if not exists payment_review_required boolean not null default false;

alter table public.ep_bookings
  drop constraint if exists ep_bookings_payment_provider_check;
alter table public.ep_bookings
  add constraint ep_bookings_payment_provider_check
  check (payment_provider in ('manual','stripe','razorpay'));

create unique index if not exists ep_bookings_razorpay_link_idx
  on public.ep_bookings(razorpay_payment_link_id)
  where razorpay_payment_link_id is not null;

-- Durable webhook inbox. It is intentionally inaccessible to browser roles.
create table if not exists public.ep_webhook_events (
  provider text not null check (provider in ('stripe','razorpay')),
  event_id text not null,
  event_type text not null,
  processing_status text not null default 'processing'
    check (processing_status in ('processing','processed','failed')),
  attempt_count integer not null default 1,
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  processed_at timestamptz,
  primary key (provider,event_id)
);

alter table public.ep_webhook_events enable row level security;
revoke all on public.ep_webhook_events from anon, authenticated;
grant select, insert, update, delete on public.ep_webhook_events to service_role;

create or replace function public.ep_claim_webhook_event(
  p_provider text,
  p_event_id text,
  p_event_type text
) returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_claimed boolean := false;
begin
  if p_provider not in ('stripe','razorpay') or p_event_id is null or char_length(p_event_id) not between 1 and 200 then
    raise exception 'Invalid webhook provider or event identifier.';
  end if;
  insert into public.ep_webhook_events(provider,event_id,event_type,processing_status,attempt_count)
  values (p_provider,p_event_id,coalesce(p_event_type,'unknown'),'processing',1)
  on conflict (provider,event_id) do update
    set event_type=excluded.event_type,
        processing_status='processing',
        attempt_count=public.ep_webhook_events.attempt_count+1,
        updated_at=now(),
        last_error=null
    where public.ep_webhook_events.processing_status='failed'
       or (public.ep_webhook_events.processing_status='processing'
           and public.ep_webhook_events.updated_at < now() - interval '5 minutes')
  returning true into v_claimed;
  return coalesce(v_claimed,false);
end;
$$;

create or replace function public.ep_finish_webhook_event(
  p_provider text,
  p_event_id text,
  p_status text,
  p_error text default null
) returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count integer;
begin
  if p_status not in ('processed','failed') then
    raise exception 'Invalid webhook processing status.';
  end if;
  update public.ep_webhook_events
  set processing_status=p_status,
      last_error=case when p_status='failed' then left(coalesce(p_error,'Webhook processing failed.'),500) else null end,
      updated_at=now(),
      processed_at=case when p_status='processed' then now() else null end
  where provider=p_provider and event_id=p_event_id;
  get diagnostics v_count = row_count;
  return v_count=1;
end;
$$;

-- Replace public service lookup with a limited, intentionally public business card.
create or replace function public.ep_get_public_service(p_public_token uuid)
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'id', s.id,
    'name', s.name,
    'booking_type', s.booking_type,
    'description', coalesce(s.description,''),
    'duration_minutes', s.duration_minutes,
    'price', s.price,
    'currency', s.currency,
    'capacity', s.capacity,
    'business_name', coalesce(bp.business_name,'Service provider'),
    'support_email', coalesce(bp.support_email,''),
    'support_phone', coalesce(bp.support_phone,''),
    'website_url', coalesce(bp.website_url,''),
    'privacy_policy_url', coalesce(bp.privacy_policy_url,''),
    'terms_url', coalesce(bp.terms_url,''),
    'privacy_notice_version', coalesce(bp.privacy_notice_version,'v1')
  )
  from public.ep_services s
  left join public.ep_business_profiles bp on bp.user_id=s.user_id
  where s.public_token=p_public_token
    and s.public_booking_enabled=true
    and s.is_active=true
  limit 1;
$$;

drop function if exists public.ep_create_public_booking(uuid,text,text,text,timestamptz,timestamptz,integer,text);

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
  p_privacy_acknowledged boolean
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_service public.ep_services;
  v_booking public.ep_bookings;
  v_used integer;
  v_total numeric(12,2);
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

  select * into v_service
  from public.ep_services
  where public_token=p_public_token and public_booking_enabled=true and is_active=true
  for update;
  if not found then
    raise exception 'This booking page is unavailable or disabled.';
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
    privacy_notice_version,privacy_acknowledged_at
  ) values (
    v_service.user_id,v_service.id,trim(p_customer_name),lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''),
    p_starts_at,p_ends_at,p_quantity,v_total,'pending',
    case when v_total>0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),''),
    trim(p_privacy_notice_version),now()
  ) returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,'starts_at',v_booking.starts_at,'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,'price_total',v_booking.price_total,
    'status',v_booking.status,'payment_status',v_booking.payment_status
  );
end;
$$;

revoke all on function public.ep_claim_webhook_event(text,text,text) from public, anon, authenticated;
revoke all on function public.ep_finish_webhook_event(text,text,text,text) from public, anon, authenticated;
grant execute on function public.ep_claim_webhook_event(text,text,text) to service_role;
grant execute on function public.ep_finish_webhook_event(text,text,text,text) to service_role;
revoke all on function public.ep_get_public_service(uuid) from public;
grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
revoke all on function public.ep_create_public_booking(uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean) from public;
grant execute on function public.ep_create_public_booking(uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean) to anon, authenticated;
