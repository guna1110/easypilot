-- Restrict public booking creation to the trusted application server.
-- Apply after booking_schema_v5.sql. Safe to re-run.
-- Public service details remain available through ep_get_public_service(uuid).
-- Customer booking creation must pass through server-side Turnstile and shared throttling.

revoke all on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) from public, anon, authenticated;

grant execute on function public.ep_create_public_booking(
  uuid,text,text,text,timestamptz,timestamptz,integer,text,text,boolean,text,text,text
) to service_role;

notify pgrst, 'reload schema';
