-- EasyPilot Universal Booking Engine V2
-- Run after booking_schema.sql. Safe to run repeatedly.

alter table public.ep_services
  add column if not exists public_booking_enabled boolean not null default false,
  add column if not exists public_token uuid not null default gen_random_uuid();

alter table public.ep_bookings
  add column if not exists payment_status text not null default 'not_required',
  add column if not exists stripe_session_id text,
  add column if not exists stripe_payment_intent text,
  add column if not exists public_confirmation_token uuid not null default gen_random_uuid();

alter table public.ep_bookings
  drop constraint if exists ep_bookings_payment_status_check;
alter table public.ep_bookings
  add constraint ep_bookings_payment_status_check
  check (payment_status in ('not_required','unpaid','paid','failed','expired','refunded'));

create unique index if not exists ep_services_public_token_idx
  on public.ep_services(public_token);
create unique index if not exists ep_bookings_public_confirmation_token_idx
  on public.ep_bookings(public_confirmation_token);
create unique index if not exists ep_bookings_stripe_session_idx
  on public.ep_bookings(stripe_session_id) where stripe_session_id is not null;

-- Public service lookup exposes only safe, intentionally public catalog fields.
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
    'capacity', s.capacity
  )
  from public.ep_services s
  where s.public_token = p_public_token
    and s.public_booking_enabled = true
    and s.is_active = true
  limit 1;
$$;

-- Public bookings are always pending. The customer cannot see or change other bookings.
-- The service row lock serializes booking attempts and protects resource capacity.
create or replace function public.ep_create_public_booking(
  p_public_token uuid,
  p_customer_name text,
  p_customer_email text,
  p_customer_phone text,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_quantity integer,
  p_notes text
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
  if p_customer_email is null or char_length(p_customer_email) > 254
     or p_customer_email !~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'Enter a valid email address.';
  end if;
  if p_starts_at is null or p_ends_at is null or p_starts_at <= now() or p_ends_at <= p_starts_at then
    raise exception 'Choose a future time range with an end after the start.';
  end if;
  if p_quantity is null or p_quantity < 1 or p_quantity > 100000 then
    raise exception 'Quantity must be between 1 and 100,000.';
  end if;
  if char_length(coalesce(p_customer_phone,'')) > 40 or char_length(coalesce(p_notes,'')) > 2000 then
    raise exception 'Phone or notes field is too long.';
  end if;

  select * into v_service
  from public.ep_services
  where public_token = p_public_token
    and public_booking_enabled = true
    and is_active = true
  for update;

  if not found then
    raise exception 'This booking page is unavailable or disabled.';
  end if;

  if p_ends_at - p_starts_at <> make_interval(mins => v_service.duration_minutes) then
    raise exception 'The selected time range does not match this service duration.';
  end if;

  select coalesce(sum(quantity),0)::integer into v_used
  from public.ep_bookings
  where user_id = v_service.user_id
    and service_id = v_service.id
    and status in ('pending','confirmed')
    and starts_at < p_ends_at
    and ends_at > p_starts_at;

  if v_used + p_quantity > v_service.capacity then
    raise exception 'This time is no longer available. Please choose another time.';
  end if;

  v_total := v_service.price * p_quantity;

  insert into public.ep_bookings (
    user_id, service_id, customer_name, customer_email, customer_phone,
    starts_at, ends_at, quantity, price_total, status, payment_status, notes
  ) values (
    v_service.user_id, v_service.id, trim(p_customer_name), lower(trim(p_customer_email)),
    nullif(trim(coalesce(p_customer_phone,'')),''), p_starts_at, p_ends_at,
    p_quantity, v_total, 'pending',
    case when v_total > 0 then 'unpaid' else 'not_required' end,
    nullif(trim(coalesce(p_notes,'')),'')
  )
  returning * into v_booking;

  return jsonb_build_object(
    'id',v_booking.id,
    'starts_at',v_booking.starts_at,
    'ends_at',v_booking.ends_at,
    'quantity',v_booking.quantity,
    'price_total',v_booking.price_total,
    'status',v_booking.status,
    'payment_status',v_booking.payment_status,
    'public_confirmation_token',v_booking.public_confirmation_token
  );
end;
$$;

-- The server attaches Checkout using the one-time private confirmation token.
create or replace function public.ep_attach_checkout_session(
  p_confirmation_token uuid,
  p_checkout_session_id text
) returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count integer;
begin
  if p_checkout_session_id is null or p_checkout_session_id !~ '^cs_[A-Za-z0-9_]+$' then
    raise exception 'Invalid Checkout session identifier.';
  end if;
  update public.ep_bookings
  set stripe_session_id = p_checkout_session_id
  where public_confirmation_token = p_confirmation_token
    and status = 'pending'
    and payment_status = 'unpaid'
    and stripe_session_id is null;
  get diagnostics v_count = row_count;
  return v_count = 1;
end;
$$;

-- Roll back an unpaid public booking if Checkout creation fails.
create or replace function public.ep_cancel_public_booking(p_confirmation_token uuid)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count integer;
begin
  update public.ep_bookings
  set status='cancelled', payment_status='failed'
  where public_confirmation_token = p_confirmation_token
    and status='pending'
    and payment_status='unpaid'
    and stripe_session_id is null;
  get diagnostics v_count = row_count;
  return v_count = 1;
end;
$$;

create or replace function public.ep_booking_analytics()
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'total', count(*),
    'upcoming', count(*) filter (where starts_at >= now() and status in ('pending','confirmed')),
    'pending', count(*) filter (where status='pending'),
    'confirmed', count(*) filter (where status='confirmed'),
    'cancelled', count(*) filter (where status='cancelled'),
    'completed', count(*) filter (where status='completed'),
    'paid_count', count(*) filter (where payment_status='paid'),
    'paid_revenue_by_currency', coalesce((
      select jsonb_object_agg(revenue.currency, revenue.amount)
      from (
        select s.currency, sum(b.price_total) as amount
        from public.ep_bookings b
        join public.ep_services s on s.id=b.service_id and s.user_id=b.user_id
        where b.user_id=(select auth.uid()) and b.payment_status='paid'
        group by s.currency
      ) revenue
    ), '{}'::jsonb)
  )
  from public.ep_bookings
  where user_id = (select auth.uid());
$$;

revoke all on function public.ep_get_public_service(uuid) from public;
revoke all on function public.ep_create_public_booking(uuid,text,text,text,timestamptz,timestamptz,integer,text) from public;
revoke all on function public.ep_attach_checkout_session(uuid,text) from public;
revoke all on function public.ep_cancel_public_booking(uuid) from public;
revoke all on function public.ep_booking_analytics() from public;

grant execute on function public.ep_get_public_service(uuid) to anon, authenticated;
grant execute on function public.ep_create_public_booking(uuid,text,text,text,timestamptz,timestamptz,integer,text) to anon, authenticated;
grant execute on function public.ep_attach_checkout_session(uuid,text) to anon;
grant execute on function public.ep_cancel_public_booking(uuid) to anon;
grant execute on function public.ep_booking_analytics() to authenticated;
