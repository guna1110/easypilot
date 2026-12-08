# EasyPilot workspace security operations

## Apply the database migration

Apply these SQL files in the Supabase SQL Editor in order, if they have not already been applied:

1. `supabase_schema.sql`
2. `booking_schema.sql`
3. `booking_schema_v2.sql`
4. `booking_schema_v3.sql`
5. `booking_schema_v4.sql`
6. `support_schema_v1.sql`
7. `workspace_security_v1.sql`
8. `booking_schema_v5.sql`
9. `booking_rpc_server_only_v1.sql`
10. `product_feedback_v1.sql`
11. `rpc_privilege_hardening_v1.sql`

The workspace migration is additive and preserves existing `user_id` ownership for existing single-user workspaces. Booking self-service and duplicate-request protection are added by the subsequent `booking_schema_v5.sql` migration. It adds an owner-centric workspace membership table; invited users share the owner's existing data only while their membership is active. An inactive/revoked membership does not fall back to a personal workspace.

The workspace migration also replaces RLS policies and booking RPCs. The production project has five follow-on migrations applied: `workspace_security_v1`, `booking_schema_v5`, `product_feedback_v1`, `booking_rpc_server_only_v1`, and `rpc_privilege_hardening_v1`. The application calls the booking-creation RPC through the server-only Supabase secret; the final permission migration removes direct `anon` and `authenticated` execute access so clients cannot bypass Turnstile or shared throttling. The permission-hardening migration also locks the unused legacy checkout-attach and public-cancel RPCs to `service_role`, and limits the intentionally public service-card lookup to `anon` only. The current application uses the newer server-only customer-management RPCs. The GitHub PostgreSQL CI suite applies every migration from an empty database and runs the workspace isolation and booking self-service smoke tests.

## Workspace roles

| Role | Read workspace data | Approve AI workflows / update tasks | Manage bookings | Manage services/profile | Invite/revoke members | View audit |
|---|---|---|---|---|---|---|
| Owner | Yes | Yes | Yes | Yes | All roles | Yes |
| Manager | Yes | Yes | Yes | Yes | Staff / read-only only | Yes |
| Staff | Yes | Yes | Yes | No | No | No |
| Read-only | Yes | No | No | No | No | No |

Owners keep the existing workspace's original user ID. A member account is linked to one workspace, and role checks are enforced in Postgres RLS and booking RPCs as well as the application API. Service-role credentials stay on the server.

Invitations use Supabase Auth's email invitation flow. Confirm that Supabase Auth email delivery and the allowed redirect URL are configured before inviting real colleagues. If an invitation email is not received, check Supabase Auth logs and the recipient's spam folder before retrying.

## Audit log

Database triggers write audit events for workflow runs, tasks, services, bookings, business-profile changes and membership changes. The log stores actor, role, action, table, record ID, timestamp and changed column names. It deliberately does not copy customer names, email addresses, phone numbers, notes, file contents or other changed values.

Owners and managers can view the latest 200 events in Workspace → Audit trail. Normal authenticated users cannot insert, update or delete audit records. The trigger owns audit writes; application users have read-only access according to RLS.

## Shared rate limiting

Public service lookups, public booking submissions, AI analysis, file analysis and support-ticket creation use the Postgres-backed shared rate-limit RPC when the server-only Supabase secret key is configured and the workspace migration is applied. Booking submission is accepted only through the EasyPilot server, which enforces Turnstile and the shared limiter before calling the service-role-only RPC. The bucket stores a SHA-256 digest of route and client IP rather than the raw IP address. The process-local limiter remains a fallback if the migration/RPC is unavailable; that fallback is not consistent across instances and must not be treated as production-grade distributed protection.

The service prunes old shared buckets through `ep_prune_rate_limit_buckets()`. Schedule this service-role-only RPC from a trusted maintenance job, or periodically remove buckets older than two days using the Supabase SQL Editor.

## Turnstile anti-bot check

EasyPilot supports Cloudflare Turnstile on public booking forms. Add the following server environment variables in Render:

- `TURNSTILE_SITE_KEY` — the public site key for the EasyPilot hostname.
- `TURNSTILE_SECRET_KEY` — the matching secret key; server only.
- `TURNSTILE_REQUIRED=true` — make missing/failed verification a hard rejection.

Use the same Turnstile widget configuration for the production hostname and any preview/staging hostname. Never put the secret key in GitHub or browser code. Until both keys are added and the deployed public booking form displays the challenge, CAPTCHA is not active; shared rate limiting still applies once the SQL migration is installed.

## Data export and deletion requests

Workspace → Your workspace data offers a JSON export for the owner. It includes workflow runs/tasks, services, bookings, business profile, that account's support tickets, workspace memberships and audit events. The endpoint is authenticated, owner-only and sends `Cache-Control: no-store`.

Workspace → Data deletion request records a tracked request for owner review. It does not immediately delete records. Fulfilment must be coordinated with the business owner, applicable recordkeeping obligations, backups and connected vendors (Supabase, Render, Gemini, email and payment providers). Do not promise deletion from backups or external providers until each retention process has been verified. A deletion operation must preserve legally required financial/audit records and avoid deleting another tenant's data.

## Support reply notifications

Staff replies are sent by email only when SMTP is configured in Render. If SMTP is not configured or delivery fails, the reply is still saved to the customer's ticket history; the customer can read it after signing in. Configure SMTP credentials as server-only environment variables and test delivery before promising an email response SLA.

## Launch checks still required

- Add `TURNSTILE_SITE_KEY` and `TURNSTILE_SECRET_KEY` in Render, set `TURNSTILE_REQUIRED=true`, and test valid, invalid and expired challenges. These variables are not currently present on the service, so CAPTCHA is not yet active.
- Configure SMTP and verify support/booking email delivery.
- Configure and test Supabase backup retention and a restore drill in a non-production project.
- Configure an external uptime/alerting destination and an incident owner.
- Confirm custom domain, TLS, WAF/edge protections and production data retention with the business owner.
- Perform a security review/penetration test before public-scale traffic.

This guide documents application controls; it is not a claim of a penetration test, compliance certification, or guaranteed service availability.


## Product feedback and public status

The public `/status` page exposes application and Supabase availability checks without exposing credentials. AI and email indicators report whether the relevant server-side configuration exists; they do not run test completions or send test emails.

Signed-in customers can submit general, bug, feature or experience feedback with an optional rating. RLS restricts customers to their own feedback history. Authorized support agents can review the latest 200 entries through the Staff Inbox. The production `product_feedback_v1` migration is applied; customer feedback RLS is active.
