-- Tighten legacy RPC grants left over from the original public booking/payment flow.
-- The current application does not call these legacy helpers directly.
-- Keep them available only to the trusted server role for backward-compatible internal use.

revoke all on function public.ep_attach_checkout_session(uuid,text)
  from public, anon, authenticated;
grant execute on function public.ep_attach_checkout_session(uuid,text)
  to service_role;

revoke all on function public.ep_cancel_public_booking(uuid)
  from public, anon, authenticated;
grant execute on function public.ep_cancel_public_booking(uuid)
  to service_role;

-- This RPC intentionally exposes a limited public service card to public booking pages.
-- Make that endpoint explicitly anonymous-only rather than inheriting PUBLIC execute.
revoke all on function public.ep_get_public_service(uuid)
  from public, anon, authenticated;
grant execute on function public.ep_get_public_service(uuid)
  to anon, service_role;

notify pgrst, 'reload schema';
