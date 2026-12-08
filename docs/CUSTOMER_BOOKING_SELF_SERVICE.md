# EasyPilot customer booking self-service

## Migration

Apply `booking_schema_v5.sql` after `workspace_security_v1.sql` in the Supabase SQL Editor. The complete migration order is:

1. `supabase_schema.sql`
2. `booking_schema.sql`
3. `booking_schema_v2.sql`
4. `booking_schema_v3.sql`
5. `booking_schema_v4.sql`
6. `support_schema_v1.sql`
7. `workspace_security_v1.sql`
8. `booking_schema_v5.sql`
9. `booking_rpc_server_only_v1.sql`
10. `product_feedback_v1.sql` (for the separate feedback feature)

The migration is additive and safe to re-run. It adds per-service cancellation/rescheduling cut-off windows (minutes before appointment), idempotency metadata and hashed customer-management tokens. Existing service policies default to 1,440 minutes (24 hours); owners can change these values for new services. Existing bookings retain their current status and payment state.

## Duplicate-request protection

The public booking form generates an idempotency UUID and keeps it in the browser session while a request is pending/retrying. The server hashes the key and a canonical fingerprint of the request; the database serializes public booking requests on the service row and checks the key before reserving capacity. The public service-catalogue RPC is read-only; booking creation is executable by `service_role` only and is called by the EasyPilot server after Turnstile and rate-limit checks.

- A repeated request with the same key and same details returns the existing booking, not another booking row.
- Reusing that key with different details is rejected.
- The same key is scoped to a service.
- A retry rotates the customer-management link and invalidates the previous link.
- Replays do not create another Stripe/Razorpay payment object. Payment integration remains a separate release.

The server stores only SHA-256 hashes of idempotency keys, request fingerprints and customer-management tokens.

## Customer management link

Every successful public booking response includes a private management URL; the customer also receives it by email when SMTP is configured. A customer can use it to view the booking, cancel it or request a reschedule.

- The URL contains a high-entropy bearer token; the database stores only its hash.
- Links expire after seven days.
- Successful cancellation or rescheduling rotates the token, making the old link unusable.
- A customer can only access the booking bound to that token; there is no customer ID lookup or public booking list.
- Cancellation/rescheduling is rejected after the service's configured cut-off.
- Rescheduling must use the service duration and pass the same capacity checks as a new booking.
- Cancelling a booking releases its reserved capacity.
- Payment status is not rewritten when a customer cancels. A paid cancellation sets `payment_review_required` so the business can reconcile/refund separately.

The management URL is a secret. Do not forward it to other people or place it in analytics, tickets or public posts. If a link is lost or exposed, ask the business to contact support; the current release does not include an agent-driven link reissue flow.

## Service policy settings

The service form accepts:
- `cancellation_cutoff_minutes`
- `reschedule_cutoff_minutes`

A value of 1,440 means changes are allowed until 24 hours before the scheduled start. A value of 0 means the database does not impose an advance cut-off, but the appointment must still be in the future. The service duration remains fixed; customers select a new start time and EasyPilot calculates the end time.

## Notifications and payments

SMTP is optional. If configured, EasyPilot attempts to email the customer and business on new bookings, cancellations and reschedules. Email delivery is best-effort in this release; the booking record is authoritative. Do not promise email/SMS delivery until SMTP is tested in the production account.

No payment-provider behaviour is newly activated by this release. Existing Stripe/Razorpay paths remain configuration-dependent and should not be enabled until payment ledger, refund/reconciliation and live verification work is completed.

## Validation

CI applies all migrations to a clean PostgreSQL database and tests:
- same-key repeated booking returns the original record;
- same key with changed booking details is rejected;
- management token hashes rotate after retries and after successful changes;
- previous tokens cannot retrieve the booking after rotation;
- cancellation releases capacity and preserves paid payment state for manual review;
- rescheduling into a full slot fails and an available slot succeeds;
- customer-management RPCs and the booking-creation RPC are not executable by browser roles; only the server role can create bookings;
- Turnstile success, failure and required-key configuration are unit tested.

Production migration status is tracked through Supabase migration history. The two migrations `workspace_security_v1` and `booking_schema_v5` have been applied to the Easypilot production project; `booking_rpc_server_only_v1` is the follow-on permission hardening step.
