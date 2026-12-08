# EasyPilot Product Readiness Roadmap

## Delivery status — payments remain last

The following non-payment application work has been merged into `main` and deployed to Render. The five current EasyPilot Supabase migrations (`workspace_security_v1`, `booking_schema_v5`, `product_feedback_v1`, `booking_rpc_server_only_v1`, and `rpc_privilege_hardening_v1`) are applied:

1. Customer support centre — authenticated tickets, customer-only ticket history, staff inbox, role-verified staff replies and optional SMTP reply notifications.
2. Guided onboarding — first-run checklist, workspace setup links and pilot guidance.
3. Workspace security — owner/manager/staff/read-only membership roles, server-issued invitations, revocation, role checks, RLS-aware data access and workspace-aware booking RPCs.
4. Audit and privacy foundation — trigger-based metadata audit log, owner-only JSON export and tracked deletion requests.
5. Abuse controls — shared Postgres rate-limit buckets and optional Cloudflare Turnstile verification on public bookings.
6. Customer success — public service-status page, authenticated product feedback with customer-only history and staff feedback inbox.
7. Operations documentation — workspace security guide, privacy request handling and incident response runbook.

## Production activation steps

- Production Supabase migrations `workspace_security_v1`, `booking_schema_v5`, `product_feedback_v1`, `booking_rpc_server_only_v1`, and `rpc_privilege_hardening_v1` are applied and recorded in migration history. Public booking creation and customer-management RPCs are service-role only; the public service-card RPC is explicitly `anon`-only. Two unused legacy checkout/cancel helpers are service-role only.
- Verify shared rate limiting by running the new migration smoke tests against a staging Supabase project; check that Render logs do not show the local-fallback warning.
- Set the production `TURNSTILE_SITE_KEY`, `TURNSTILE_SECRET_KEY` and `TURNSTILE_REQUIRED=true` values in Render, then test valid, invalid and expired challenges.
- Configure SMTP if support-reply email notifications are required.
- Configure Supabase backup retention and complete a restore drill in a non-production project.
- Configure uptime/error alerts, an incident owner, custom domain/TLS and any required WAF/edge protection.
- Review and fulfil privacy requests against actual vendor and backup retention policies; the application records requests but does not silently purge data.
- Keep payments, refunds and settlement reconciliation out of this release.

## Customer support V1

- Signed-in users can create tickets and see only tickets belonging to their authenticated account.
- Ticket categories: account, billing, workflow, booking, bug, feature and general.
- Staff authorization is verified server-side using the exact configured staff allowlist and a server-only Supabase credential.
- Staff replies/status changes are persisted. Email notifications are attempted only when SMTP is configured; ticket history remains the durable customer channel.
- Staff inbox currently loads the latest 200 tickets. Search/status filtering applies to that loaded set.

## Workspace role model

- Owner: full access, member administration and audit viewing.
- Manager: workspace operations, service/profile configuration, audit view, invite staff/read-only users.
- Staff: read workspace data, approve AI workflows, update tasks and manage bookings; no service/profile or member configuration.
- Read-only: view workspace data only.

The database migration preserves existing owner `user_id` records and applies membership-based RLS to the affected tables. Existing single-user workspace behaviour remains the default until members are invited.

## Remaining limitations — do not market as completed

- Workspace security, booking self-service, server-only booking RPC permissions and product-feedback schema are active in production.
- Turnstile is integrated but cannot challenge users until matching site/secret keys are entered in Render.
- Deletion is a tracked manual request, not an automated full-erasure workflow. Backup and vendor copies require separate handling.
- No automated retention scheduler for customer/business records.
- No agent-driven customer management-link reissue flow or complete customer CRM portal.
- No restore drill has been performed by this implementation work; configure and verify backups under the actual Supabase plan.
- No independent penetration test, formal compliance certification, external uptime SLA or production-scale load test.
- No external WAF configuration has been proven. Postgres-backed throttling protects application routes only after the production migration is applied.
- No SMS/WhatsApp, calendar/roster integration or multi-location scheduling.
- No complete payment ledger, refunds, disputes or settlement reconciliation. Payments stay last.

## CI evidence

GitHub Actions applies the SQL migrations to a clean PostgreSQL 16 database, runs Python/frontend tests, and executes booking plus workspace security smoke tests. Passing CI does not prove that the production Supabase project has been migrated or that third-party credentials work.


## Customer booking self-service V5

The V5 migration and application UI add private, expiring customer management links for booking lookup/cancellation/rescheduling, service-configurable policy windows, capacity-safe rescheduling, and database-enforced idempotency for repeated public requests. The production V5 migration is applied. A follow-up security patch ensures the booking-creation RPC is service-role only so Turnstile and shared throttling cannot be bypassed through direct PostgREST calls. See `docs/CUSTOMER_BOOKING_SELF_SERVICE.md`.

Production migrations for workspace security, booking self-service and server-only booking creation are applied. Turnstile and SMTP remain separate hosting configurations. Cancellation of a paid booking preserves the paid payment state and raises a manual review flag; it does not issue a refund. Payment ledger, refunds and reconciliation remain deferred.


## Customer success and status V1

The public `/status` page checks application/database availability. AI and email indicators report configuration, not synthetic delivery tests. The signed-in Help & Support page includes product feedback submission and customer-only feedback history; authorized support agents can review feedback in the Staff Inbox. The production `product_feedback_v1` migration is applied; RLS restricts each customer's feedback history to their own account. This is not a third-party uptime monitor or SLA.
