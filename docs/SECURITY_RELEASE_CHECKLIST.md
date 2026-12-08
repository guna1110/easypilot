# EasyPilot security and commercial release checklist

Use this checklist before moving from a supervised pilot to public customer traffic. A checked item should have evidence attached (test result, configuration record, signed agreement or runbook), not just an assumption.

## Identity, access and tenant isolation
- [x] Add workspace-aware row-level security policies and least-privilege owner/manager/staff/read-only roles in `workspace_security_v1.sql` (production activation still requires applying the migration).
- [x] Add PostgreSQL CI tests for cross-workspace reads, role-limited writes and booking RPC permissions.
- [x] Add server-side team invitations, role changes and membership revocation (production activation still requires applying the migration).
- [ ] Require MFA for business-owner and provider accounts where available.
- [ ] Review account recovery, offboarding and support impersonation procedures.

## Secrets and hosting
- [ ] Keep Gemini, SMTP, Razorpay, Stripe and Supabase secret keys in server-side environment variables only.
- [ ] Rotate any secret that was ever committed, pasted into a browser, or shared in a support channel.
- [ ] Check Render deploy logs and environment history for accidental secret exposure.
- [ ] Set a stable HTTPS PUBLIC_APP_URL.
- [ ] Configure a custom domain, DNS, TLS and domain renewal monitoring.
- [ ] Configure production, staging and development credentials separately.
- [ ] Enable database backups and test restore.

## Public endpoint protections
- [x] Add a shared Postgres-backed distributed rate-limiter RPC (production activation requires applying `workspace_security_v1.sql`; local in-process fallback is not multi-instance safe).
- [x] Integrate Cloudflare Turnstile for public bookings (production activation requires site and secret keys in Render).
- [ ] Monitor public booking failures and repeated attempts.
- [ ] Test request-size limits and throttling through the deployed proxy.
- [ ] Keep query strings and booking tokens out of access logs and analytics.
- [ ] Review security headers and Content Security Policy in the actual deployed site.

## Payments
- [ ] Complete provider KYC and verify live payment eligibility.
- [ ] Test payment success, failure, expiry, duplicate webhook, delayed webhook and out-of-order webhook cases.
- [ ] Verify webhook signatures using the raw request body.
- [ ] Test a payment that arrives after the business cancelled the booking; reconcile/refund manually.
- [ ] Reconcile payment provider dashboard totals to EasyPilot booking/payment records.
- [ ] Document who approves refunds and who handles disputes/chargebacks.
- [ ] Do not switch from test to live keys until all test scenarios pass.

## Privacy and data handling
- [ ] Identify the business that determines each booking's purposes and means of processing.
- [ ] Publish a business-specific privacy notice and terms/cancellation policy.
- [ ] Map data collected, database tables, AI requests, hosting, email and payment vendors.
- [ ] Avoid collecting health/diagnostic information in the current booking notes field.
- [ ] Define retention periods, deletion rules, and backup expiry with each business; privacy deletion requests are currently tracked for manual fulfilment.
- [x] Add metadata-only audit triggers for runs, tasks, services, bookings, business profiles and workspace memberships.
- [ ] Verify customer acknowledgement is stored with the correct privacy-notice version and timestamp.
- [ ] Provide a customer contact route for access, correction, deletion and complaints.
- [ ] Review cross-border processing, vendor agreements and applicable India privacy obligations with counsel.

## AI workflow safety
- [ ] Use synthetic data for demos and evaluation.
- [ ] Keep human approval before external actions or high-impact decisions.
- [ ] Test extraction quality on representative documents and record error rates.
- [ ] Redact or avoid personal/sensitive data before sending documents to an AI provider.
- [ ] Add retention and deletion controls for uploaded files and AI logs before real confidential use.
- [ ] Do not market legal, medical, financial or safety decisions as automated outputs.

## Business operations
- [ ] Sign a pilot scope and service agreement with each business.
- [ ] Define support hours, escalation contact and incident process.
- [ ] Agree on uptime and response expectations; do not advertise an SLA without monitoring and capacity evidence.
- [ ] Set up billing, invoicing, tax/accounting and refunds with a qualified professional.
- [x] Add owner-only JSON workspace export and tracked deletion requests.
- [ ] Define and test the end-to-end customer offboarding/deletion process across backups and external vendors.
- [ ] Review the product exclusions in the commercial launch playbook.

## Known current MVP gaps

- Production Supabase migration `workspace_security_v1.sql` still needs to be applied to activate memberships, audit logs and shared database rate limits.
- Turnstile requires matching production keys; otherwise CAPTCHA is not active.
- Data deletion is a tracked request, not automated full erasure; vendor and backup retention requires manual handling.
- Product feedback is available with customer-only RLS and staff review; status-page checks are basic application/database probes, not external uptime monitoring.
- Backup retention and a non-production restore drill have not been verified by this implementation.
- No external WAF, independent penetration test, formal compliance certification, production-scale load test or uptime SLA.
- No customer self-service booking cancellation/rescheduling.
- No automated refunds, payment ledger, settlement reconciliation or chargeback workflow.
- No calendar/roster integration, recurring availability, multi-location scheduling or SMS/WhatsApp notifications.

## V4 payment event reliability
The latest release records payment state changes and webhook de-duplication atomically in PostgreSQL. Transactional customer emails are stored in a durable outbox and retried by a background worker. This is still not a full payment ledger or refund system; reconcile provider settlement reports against booking records and handle chargebacks/refunds through the provider dashboard.
