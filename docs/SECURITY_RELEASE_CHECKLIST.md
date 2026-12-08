# EasyPilot security and commercial release checklist

Use this checklist before moving from a supervised pilot to public customer traffic. A checked item should have evidence attached (test result, configuration record, signed agreement or runbook), not just an assumption.

## Identity, access and tenant isolation
- [ ] Confirm Supabase row-level security is enabled for every business/customer table.
- [ ] Test that one business user cannot read or modify another business's profile, services, bookings, tasks or workflow runs.
- [ ] Add multi-user roles and least-privilege staff permissions before onboarding businesses with several employees.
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
- [ ] Enable an edge WAF or distributed rate limiter before scaling. Current in-process limits reset on restart and are not shared by multiple application instances.
- [ ] Add CAPTCHA or another bot/challenge mechanism to public booking forms.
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
- [ ] Define retention periods, deletion rules, backup expiry and support-access logging.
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
- [ ] Define a customer offboarding and data export/deletion process.
- [ ] Review the product exclusions in the commercial launch playbook.

## Known current MVP gaps
- No multi-user roles or granular staff permissions.
- No distributed rate limit/WAF or CAPTCHA built into the app.
- No customer self-service cancellation/rescheduling.
- No automated refunds or financial settlement reconciliation.
- No calendar/roster integration or recurring availability rules.
- No SMS/WhatsApp notifications.
- No fully automated data subject request workflow or organisation-wide retention scheduler.
- No independent penetration test or formal compliance certification.


## V4 payment event reliability
The latest release records payment state changes and webhook de-duplication atomically in PostgreSQL. Transactional customer emails are stored in a durable outbox and retried by a background worker. This is still not a full payment ledger or refund system; reconcile provider settlement reports against booking records and handle chargebacks/refunds through the provider dashboard.
